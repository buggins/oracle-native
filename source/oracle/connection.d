/++
A connection to Oracle Database: connecting (the listener handshake, TLS,
the TTC negotiation, O5LOGON), statements and their responses.

Example:
---
auto conn = new Connection("oracle://scott:tiger@localhost:1521/FREEPDB1");
scope (exit)
    conn.close();
conn.exec("CREATE TABLE t (id NUMBER, name VARCHAR2(50))");
conn.exec("INSERT INTO t VALUES (1, 'one')");
conn.commit();
foreach (row; conn.query("SELECT id, name FROM t ORDER BY id"))
    writeln(row.getLong(0), " ", row.getString(1));
---

Copyright: Copyright © 2026, Vadim Lopatin
License:   $(LINK2 https://www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
+/
module oracle.connection;

import std.conv : to;
import dbwire.client.hosts : connectFirst, orderHosts;
import dbwire.client.pool : IdleCheck, Poolable;
import dbwire.io.backend : IoBackend, backendFor;
import dbwire.io.buffer : BufferedReader, StringArena;
import dbwire.io.transport : Transport, UrgentDataTransport;
import dbwire.tls.transport : TlsContext, TlsOptions, TlsTransport;
import core.thread : Thread;
import core.time : Duration, MonoTime;
import oracle.exception;
import oracle.protocol.auth;
import oracle.protocol.execute;
import oracle.protocol.messages;
import oracle.protocol.negotiate;
import oracle.protocol.tns;
import oracle.protocol.ttc : TtcReader, TtcWriter;
import oracle.lob : Lob, LobOperation, LobRequest, LobResponse, buildLobOperation;
import oracle.mapping : RowRange, columnNames, fieldParameters, fieldPositions, fillFieldParameters, quoteIdentifier,
    readStruct, readValue;
import oracle.result : BatchResult, QueryResult;
import oracle.settings : ConnectionOptions, HostPort, Purity, sameDistinguishedName;
import oracle.pipeline : Pipeline, PipelineOp, PipelineOpKind, PipelineResult;
import oracle.params : BindDirection, Parameter, Placeholders, findPlaceholders, maxBindBytes, parameters,
    rewritePlaceholders;
import oracle.statement : StatementKind, classify;
import std.range.primitives : ElementType, isInputRange;
import dbwire.io.backend : IoLock;
import oracle.types.typeinfo : CharsetForm, ColumnInfo, OracleType;
import std.datetime.timezone : TimeZone;
import std.datetime.timezone : UTC;
import std.typecons : Rebindable;

/++
One connection to Oracle Database.

One call at a time: a `QueryResult` keeps the connection busy until all its
rows are read or it is closed. The connection is not thread-safe. Call
`close` when done; the garbage collector does not close it.

Transactions are explicit: changes are committed by `commit` (or by DDL
statements), unless `ConnectionOptions.autoCommit` is set.
+/
final class Connection : Poolable, IdleCheck
{
    package enum State
    {
        closed,
        ready,
        busy,
    }

    package State state = State.closed;
    package ConnectionOptions options;
    private IoBackend backend;
    private Transport transport;
    private TnsStream tns;
    private TtcReader reader;
    private ubyte lastSequence;
    private ubyte negotiatedFieldVersion;
    private ubyte serverFieldVersion;
    private ServerInfo serverInfo;
    private HostPort connectedHost;
    private KeyValue[] sessionValues;
    private uint[] cursorsToClose; // closed with the next call
    private EndToEnd endToEnd; // end-to-end attributes, changes sent with the next call
    private CachedStatement[string] statements; // the statement cache, by SQL text
    private ulong useCounter; // for the least recently used statement
    private IoLock writeLock; // writes from cancel() and the calls
    private UrgentDataTransport urgentTransport; // out-of-band breaks: set when the server accepted them (#80)
    private shared bool cancelPending; // an INTERRUPT was sent and its ORA-01013 not yet read
    private bool inCall; // a request is sent or its response not yet read (`guarded` is running)
    private bool callRunning; // a call (after the login) is sent and its response being read: the call timeout applies
    private bool timedOut; // the call timeout sent the INTERRUPT of the current call
    private bool awaitingAck; // the call timeout ran out with an INTERRUPT pending: the server's answer is due
    private Duration callTimeoutValue; // `callTimeout`: for the calls that start from now on
    private Duration currentCallTimeout; // the call timeout of the current call, taken when it started
    private Duration timeoutLeft; // what is left of the call timeout for the current call
    private Duration ackLeft; // after the call timeout: what is left of the 5 seconds without data (restarted by data)
    private Thread owner; // fiber mode: the thread the connection belongs to
    package ulong lease; // counts the times a pool handed the connection out; LOBs of an earlier lease are refused
    private TlsOptions tlsOptions; // options.effectiveTls(), read once when connecting
    private uint lastCallStatus;
    private bool sessionReleased; // DRCP: the session went back to the server's pool; the next call attaches one
    package Rebindable!(immutable TimeZone) sessionZone; // the session time zone, for WITH LOCAL TIME ZONE values
    package Rebindable!(immutable TimeZone) databaseZone; // DBTIMEZONE: WITH LOCAL TIME ZONE values come in it
    private bool databaseZoneKnown;

    /++
    Connects and logs in.

    Throws: `ConnectionException` if no listener can be reached, all refuse the
    connection or TLS fails; `ServerException` if the server rejects the login
    (e.g. ORA-01017); `ClientException` for invalid options.
    +/
    this(ConnectionOptions options) @safe
    {
        this.options = options;
        callTimeoutValue = options.callTimeout;
        connect();
    }

    /++
    Connects with a connection string: a URL (`oracle://...`), Easy Connect
    (`host:port/service`), a connect descriptor (`(DESCRIPTION=...)`) or a
    connect alias from `tnsnames.ora`; see `ConnectionOptions.parse`.
    +/
    this(string connectString) @safe
    {
        this(ConnectionOptions.parse(connectString));
    }

    /// Connects with a connection string and credentials.
    this(string connectString, string user, string password) @safe
    {
        auto o = ConnectionOptions.parse(connectString);
        o.user = user;
        o.password = password;
        this(o);
    }

    version (unittest)
    {
        /++
        A connection over `t` (a `MockTransport` with scripted responses, see
        `oracle.protocol.scripted`), logged in already, in thread mode.
        +/
        package static Connection scripted(Transport t, ubyte fieldVersion = 13,
                ConnectionOptions o = ConnectionOptions.init) @safe
        {
            return new Connection(t, fieldVersion, o);
        }

        private this(Transport t, ubyte fieldVersion, ConnectionOptions o) @safe
        {
            import dbwire.io.backend : IoMode;

            options = o;
            callTimeoutValue = o.callTimeout;
            backend = backendFor(IoMode.phobos);
            writeLock = backend.newLock();
            transport = t;
            tns = new TnsStream(t);
            tns.beforeRead = &awaitResponseData;
            tns.writeLock = writeLock;
            tns.largeLengths = true;
            urgentTransport = cast(UrgentDataTransport) t;
            reader = TtcReader(new BufferedReader(tns), new StringArena);
            negotiatedFieldVersion = serverFieldVersion = fieldVersion;
            sessionZone = UTC();
            databaseZone = UTC();
            databaseZoneKnown = true;
            state = State.ready;
        }
    }

    /++
    The call timeout of the calls that start from now on
    (`ConnectionOptions.callTimeout` until changed); `Duration.zero` or less:
    no limit. A call that is running keeps the timeout it started with; each
    fetch of more rows of a `QueryResult` is a call of its own, so it takes the
    value current when it starts. A `ConnectionPool` restores the value of the options when a connection is
    returned, so one borrower's setting doesn't carry over to the next (#84).
    Like every call except `cancel()`, use it from the thread or task that uses
    the connection.
    +/
    @property Duration callTimeout() const @safe pure nothrow @nogc
    {
        return callTimeoutValue;
    }

    /// ditto
    @property void callTimeout(Duration timeout) @safe pure nothrow @nogc
    {
        callTimeoutValue = timeout;
    }

    /// Whether the connection is open (it may be busy).
    @property bool isOpen() const @safe pure nothrow
    {
        return state != State.closed;
    }

    /// Whether a query result is still open.
    @property bool isBusy() const @safe pure nothrow
    {
        return state == State.busy;
    }

    /// The I/O backend in use: `"phobos"` (threads) or `"vibe"` (fibers).
    @property string ioBackend() const @safe pure nothrow
    {
        return backend is null ? null : backend.name;
    }

    /// The listener the connection went to.
    @property HostPort host() const @safe pure nothrow
    {
        return connectedHost;
    }

    /// The server version, e.g. `"23.26.3.0.0"`.
    @property string serverVersion() const @safe pure
    {
        import std.conv : ConvException;
        import std.format : format;

        uint v;
        try
            v = sessionValue("AUTH_VERSION_NO").to!uint;
        catch (ConvException)
            return null;
        if (serverFieldVersion >= TtcFieldVersion.v18_1_ext1)
            return format("%d.%d.%d.%d.%d", v >> 24, (v >> 16) & 0xFF, (v >> 12) & 0x0F, (v >> 4) & 0xFF, v & 0x0F);
        return format("%d.%d.%d.%d.%d", v >> 24, (v >> 20) & 0x0F, (v >> 12) & 0xFF, (v >> 8) & 0x0F, v & 0x0F);
    }

    /// The session's ID and serial number (`V$SESSION.SID`, `SERIAL#`); with DRCP, of the session attached last.
    @property uint sessionId() const @safe pure
    {
        return sessionNumber("AUTH_SESSION_ID");
    }

    /// ditto
    @property uint serialNumber() const @safe pure
    {
        return sessionNumber("AUTH_SERIAL_NUM");
    }

    /// The service and instance the session runs on, and the database (PDB) name.
    @property string serviceName() const @safe pure nothrow
    {
        return sessionValue("AUTH_SC_SERVICE_NAME");
    }

    /// ditto
    @property string instanceName() const @safe pure nothrow
    {
        return sessionValue("AUTH_INSTANCENAME");
    }

    /// ditto
    @property string databaseName() const @safe pure nothrow
    {
        return sessionValue("AUTH_DBNAME");
    }

    /// The longest identifier the server accepts (30 before 12.2, 128 since).
    @property uint maxIdentifierLength() const @safe pure
    {
        const n = sessionNumber("AUTH_MAX_IDEN_LENGTH");
        return n ? n : 30;
    }

    /// The TTC field version in use: the lower of the client's and the server's.
    @property ubyte fieldVersion() const @safe pure nothrow
    {
        return negotiatedFieldVersion;
    }

    /++
    Whether the server takes several calls without waiting for each response
    (pipelining, 23ai: it ends every response with an END_OF_RESPONSE
    message). `Pipeline.run` runs the calls one by one otherwise.
    +/
    @property bool supportsPipelining() const @safe pure nothrow
    {
        return tns !is null && tns.endOfResponse;
    }

    /// Whether the session has uncommitted changes (as of the last call).
    @property bool inTransaction() const @safe pure nothrow
    {
        return (lastCallStatus & 0x02) != 0;
    }

    /++
    End-to-end attributes of the session, shown in `V$SESSION` and by
    `SYS_CONTEXT('USERENV', ...)` for monitoring and tracing: the client
    identifier (`CLIENT_IDENTIFIER`), module (`MODULE`), action (`ACTION`),
    client information (`CLIENT_INFO`) and database operation (`DBOP`). A
    change is sent with the next call (no round trip of its own); null or
    empty clears the attribute.
    +/
    @property string clientIdentifier() const @safe pure nothrow
    {
        return endToEnd.values[EndToEndAttribute.clientIdentifier];
    }

    /// ditto
    @property void clientIdentifier(string value) @safe pure nothrow
    {
        setEndToEnd(EndToEndAttribute.clientIdentifier, value);
    }

    /// ditto
    @property string moduleName() const @safe pure nothrow
    {
        return endToEnd.values[EndToEndAttribute.module_];
    }

    /// ditto
    @property void moduleName(string value) @safe pure nothrow
    {
        setEndToEnd(EndToEndAttribute.module_, value);
    }

    /// ditto
    @property string action() const @safe pure nothrow
    {
        return endToEnd.values[EndToEndAttribute.action];
    }

    /// ditto
    @property void action(string value) @safe pure nothrow
    {
        setEndToEnd(EndToEndAttribute.action, value);
    }

    /// ditto
    @property string clientInfo() const @safe pure nothrow
    {
        return endToEnd.values[EndToEndAttribute.clientInfo];
    }

    /// ditto
    @property void clientInfo(string value) @safe pure nothrow
    {
        setEndToEnd(EndToEndAttribute.clientInfo, value);
    }

    /// ditto
    @property string dbOp() const @safe pure nothrow
    {
        return endToEnd.values[EndToEndAttribute.dbOp];
    }

    /// ditto
    @property void dbOp(string value) @safe pure nothrow
    {
        setEndToEnd(EndToEndAttribute.dbOp, value);
    }

    // All five end-to-end attributes go with the next call (null ones clear the attribute).
    private void resendEndToEnd() @safe pure nothrow
    {
        endToEnd.changed = (1 << endToEnd.values.length) - 1;
    }

    private void setEndToEnd(EndToEndAttribute a, string value) @safe pure nothrow
    {
        endToEnd.values[a] = value.length ? value : null;
        endToEnd.changed |= 1 << a;
    }

    /++
    Runs a statement that returns no rows (DML, DDL, a PL/SQL block) and
    returns the number of rows it changed. Arguments are bound to the
    statement's placeholders (`:1`, `:name`, or `?`), in order, or by name for
    `Parameter.named` ones; see `oracle.params` for the types.

    Throws: `ServerException` if the statement fails (the connection stays
    usable); `ClientException` if the arguments don't match the placeholders.
    +/
    ulong exec(string sql) @safe
    {
        return execResult(run(sql, null));
    }

    /// ditto
    ulong exec(Args...)(string sql, auto ref Args args) if (Args.length > 0)
    {
        return execResult(run(sql, parameters(args)));
    }

    // The row count of a statement run by `exec`; a query's result is closed (its rows are dropped).
    private static ulong execResult(QueryResult r) @safe
    {
        r.close();
        return r.rowCount;
    }

    /++
    Runs a statement and returns its result: the rows of a query (the
    connection stays busy until all rows are read or the result is closed),
    or for other statements their row count, the values of OUT and
    `RETURNING ... INTO` parameters (`QueryResult.outputs`) and the implicit
    results of PL/SQL. Arguments are bound as in `exec`.

    Throws: `ServerException` if the statement fails (the connection stays
    usable); `ClientException` if the arguments don't match the placeholders.
    +/
    QueryResult query(string sql) @safe
    {
        return run(sql, null);
    }

    /// ditto
    QueryResult query(Args...)(string sql, auto ref Args args) if (Args.length > 0)
    {
        return run(sql, parameters(args));
    }

    /++
    Runs a query (with arguments as in `exec`, if any) and returns its rows as
    structs of type `T` (see `oracle.mapping`): an input range that holds the
    connection until all rows are read or it is closed.

    Throws: `ClientException` if a field has no column; as `query`.
    +/
    RowRange!T query(T, Args...)(string sql, auto ref Args args) if (is(T == struct))
    {
        return RowRange!T(runArgs(0, sql, args));
    }

    /++
    The first row of a query as a `T` (see `query!T`); the other rows are discarded.

    Throws: `ClientException` if there is no row or a field has no column; as `query`.
    +/
    T queryRow(T, Args...)(string sql, auto ref Args args) if (is(T == struct))
    {
        auto result = runArgs(1, sql, args); // one row is fetched with the execution
        scope (exit)
            result.close();
        const positions = fieldPositions!T(result);
        if (result.empty)
            throw new ClientException("The query returned no rows");
        return readStruct!T(result, positions);
    }

    /++
    The first column of the first row of a query, as a `T` (any field type of
    `oracle.mapping`; `Nullable!T` to tell NULL apart), e.g.
    `queryValue!long("SELECT COUNT(*) FROM t")`.

    Throws: `ClientException` if there is no row, or the value can't be converted; as `query`.
    +/
    T queryValue(T, Args...)(string sql, auto ref Args args)
    {
        auto result = runArgs(1, sql, args); // one row is fetched with the execution
        scope (exit)
            result.close();
        if (result.empty || result.columns.length == 0)
            throw new ClientException("The query returned no value");
        return readValue!T(result.front[0]);
    }

    /++
    Inserts structs as rows of `table`: one column per mapped field (see
    `oracle.mapping`), with array DML, 1000 rows per round trip. The rows
    are part of the current transaction (commit them; with `autoCommit`, each
    round trip commits).

    `table` is used as given (e.g. `orders` or `sales.orders`).

    Returns: the number of rows inserted.
    Throws: `ServerException` if the server refuses a row (the rows of the
    round trips before are inserted); `ClientException` for a value that
    can't be sent.
    +/
    ulong insert(R)(string table, R rows) if (isInputRange!R && is(ElementType!R == struct))
    {
        import std.array : join;

        alias E = ElementType!R;
        enum columns = columnNames!E;
        static assert(columns.length > 0, E.stringof ~ " has no mapped fields");
        string[] quoted, placeholders;
        foreach (i, c; columns)
        {
            quoted ~= quoteIdentifier(c);
            placeholders ~= ":" ~ (i + 1).to!string;
        }
        const sql = "INSERT INTO " ~ table ~ " (" ~ quoted.join(", ") ~ ") VALUES (" ~ placeholders.join(", ") ~ ")";
        // the parameters of up to 1000 rows in one array, reused for each round trip (execMany keeps none of them)
        import std.range.primitives : hasLength;

        enum batchSize = 1000;
        static if (hasLength!R)
            size_t capacity = rows.length < batchSize ? rows.length : batchSize;
        else
            size_t capacity = 16; // grows to batchSize
        auto slab = new Parameter[capacity * columns.length];
        auto batch = new const(Parameter)[][capacity];
        size_t n;
        ulong inserted;
        foreach (ref row; rows)
        {
            if (n == capacity) // a range without a length: grow (the rows so far move along)
            {
                capacity = capacity * 2 < batchSize ? capacity * 2 : batchSize;
                auto grown = new Parameter[capacity * columns.length];
                grown[0 .. slab.length] = slab[];
                slab = grown;
                batch.length = capacity;
                foreach (i; 0 .. n)
                    batch[i] = slab[i * columns.length .. (i + 1) * columns.length];
            }
            auto params = slab[n * columns.length .. (n + 1) * columns.length];
            fillFieldParameters(row, params);
            batch[n++] = params;
            if (n == batchSize)
            {
                inserted += execMany(sql, batch).rowCount;
                n = 0;
            }
        }
        if (n)
            inserted += execMany(sql, batch[0 .. n]).rowCount;
        return inserted;
    }

    /// ditto
    ulong insert(T)(string table, T row) if (is(T == struct) && !isInputRange!T)
    {
        import std.range : only;

        return insert(table, only(row));
    }

    // `run` with arguments; `prefetch`: the rows a query fetches with its execution (0: `fetchSize`)
    private QueryResult runArgs(Args...)(uint prefetch, string sql, auto ref Args args)
    {
        static if (Args.length)
            return run(sql, parameters(args), prefetch);
        else
            return run(sql, null, prefetch);
    }

    /++
    Runs a DML statement (or PL/SQL block) once for each row of `rows` in a
    single round trip (array DML) and returns each execution's row count.
    With `batchErrors`, rows that fail don't stop the others: their errors are
    in the result; without, the first error is thrown (the rows before it are done).

    Throws: `ServerException` for errors (without `batchErrors`);
    `ClientException` if the rows don't match the placeholders or their types
    differ from row to row.
    +/
    BatchResult execMany(string sql, const(Parameter[])[] rows, bool batchErrors = false) @safe
    {
        return runMany(sql, rows, batchErrors);
    }

    /// ditto; each element of `rows` is a `Tuple` or an array of values.
    BatchResult execMany(R)(string sql, R rows, bool batchErrors = false)
            if (isInputRange!R && !is(ElementType!R : const(Parameter)[]))
    {
        import std.typecons : isTuple;

        const(Parameter[])[] converted;
        foreach (row; rows)
        {
            static if (isTuple!(typeof(row)))
                converted ~= parameters(row.expand).dup;
            else
            {
                Parameter[] values;
                foreach (v; row)
                    values ~= Parameter.of(v);
                converted ~= values;
            }
        }
        return runMany(sql, converted, batchErrors);
    }

    /++
    Whether breaks (`cancel`, the call timeout) are out-of-band on this
    connection: the `oob` option is on, the transport can send urgent data and
    the server accepted out-of-band breaks without turning them off (#80).
    +/
    @property bool outOfBandBreaks() const @safe nothrow
    {
        import core.atomic : atomicLoad;

        return tns !is null && atomicLoad(tns.oob);
    }

    /++
    Cancels the running call: a statement being executed or rows being
    fetched. The call then fails with ORA-01013 and the connection stays
    usable. This is the one method that may be called from another thread
    (or task); it does nothing when the connection isn't busy, while a
    pipeline's requests are in flight on 23ai (see `oracle.pipeline`), and for
    a fiber-mode connection called from another
    thread than its own (its socket belongs to that thread's event loop).

    Like every client's cancel, it races with the end of the call: a cancel
    that arrives after the call ended interrupts nothing, the call returns its
    result, and the server's answer to the cancel is dropped (#76). It does
    nothing either while an earlier cancel is not yet answered. The server
    notices an in-band cancel only when it polls for one: about every 2 seconds
    in a row-lock wait and 5 seconds in `DBMS_SESSION.SLEEP` with the default
    configuration, much less often with a high `BREAK_POLL_SKIP` (checked on
    18c, 21c and 23ai). With the `oob` option, where the server accepts
    out-of-band breaks (`outOfBandBreaks`), a cancel arrives within
    milliseconds (#80).
    +/
    void cancel() @safe nothrow
    {
        Exception ignored;
        sendInterrupt(ignored);
    }

    /// Sends an INTERRUPT; returns whether this call sent it (not: nothing to cancel, or it couldn't be sent: then
    /// `error` is why).
    private bool sendInterrupt(out Exception error) @safe nothrow
    {
        import core.atomic : atomicLoad, atomicStore;

        if (writeLock is null || !onOwnerThread)
            return false;
        try
        {
            // under the lock that `call` takes to check for a pending cancel and send its request
            writeLock.lock();
            scope (exit)
                writeLock.unlock();
            if ((state != State.busy && !inCall) || tns.inPipeline || atomicLoad(cancelPending))
                return false; // nothing running, or already cancelled (a second INTERRUPT would get a second answer)
            atomicStore(cancelPending, true);
            try
            {
                // out-of-band: an urgent byte first, which the server notices at once; the INTERRUPT then gets the
                // one answer whether the byte arrives or a network drops it (checked on 18c, 21c, 23ai; #80)
                if (atomicLoad(tns.oob) && urgentTransport !is null)
                    urgentTransport.sendUrgent('!'); // false (a full send buffer): in-band only
                tns.sendMarker(MarkerType.interrupt);
            }
            catch (Exception e)
            {
                // part of the marker may be out: close, so that the reading side sees a broken connection
                // (not a stream the next call's packet would follow)
                error = e;
                atomicStore(cancelPending, false);
                transport.close();
                return false;
            }
            return true;
        }
        catch (Exception e)
        {
            error = e;
            return false; // the lock failed: nothing was sent
        }
    }

    /++
    Before each read of the server's data during a call: with a call timeout,
    waits for data within what is left of it (the waits of one call are
    summed). When it runs out, sends an INTERRUPT (ORA-01013 is then thrown as
    a `StatementTimeoutException`, unless the call had ended already); from
    then on the connection is lost when 5 seconds pass without data, or when
    the INTERRUPT can't be sent. A cancel already sent through `cancel()` keeps
    its own handling (its ORA-01013 stays a `ServerException`), but its answer
    gets the same rule (#76, #88).
    +/
    private void awaitResponseData() @safe
    {
        import core.atomic : atomicLoad;
        import core.time : seconds;

        if (currentCallTimeout <= Duration.zero || !callRunning || tns.inPipeline)
            return;
        if (!awaitingAck)
        {
            if (waitWithin(timeoutLeft))
                return;
            Exception error;
            if (sendInterrupt(error))
                timedOut = true;
            else if (!atomicLoad(cancelPending)) // (a cancel already pending: its answer gets the 5 seconds)
                throw new ConnectionException("The call ran into the call timeout (" ~ currentCallTimeout.toString()
                        ~ "), and the cancel couldn't be sent" ~ (error is null ? "" : ": " ~ error.msg), error);
            awaitingAck = true;
            ackLeft = 5.seconds;
        }
        if (!waitWithin(ackLeft))
        {
            enum noAnswer = "the server sent nothing for 5 seconds after the cancel";
            throw new ConnectionException(timedOut ? "The call ran into the call timeout, and " ~ noAnswer
                    : "The call timeout ran out after a cancel, and " ~ noAnswer);
        }
        ackLeft = 5.seconds; // data came: the rest of a large response may still be on its way (#88)
    }

    /// Waits for the server's data within `budget`; subtracts the time waited from it.
    private bool waitWithin(ref Duration budget) @safe
    {
        import dbwire.io.backend : waitForData;

        if (budget <= Duration.zero)
            return tns.transport.dataAvailable();
        const start = MonoTime.currTime;
        scope (exit)
            budget -= MonoTime.currTime - start;
        return waitForData(tns.transport, budget, backend);
    }

    /// Commits the transaction.
    void commit() @safe
    {
        bareCall(FunctionCode.commit);
    }

    /// Rolls the transaction back.
    void rollback() @safe
    {
        bareCall(FunctionCode.rollback);
    }

    /// Checks that the server answers (one round trip).
    void ping() @safe
    {
        bareCall(FunctionCode.ping);
    }

    /++
    For the connection pool (dbwire's `IdleCheck`): whether this idle
    connection is still usable, without waiting for the server.

    Returns: false if it must not be used; the pool then closes and drops it.
    The server sends nothing unasked to an idle session, so any data, the end
    of the stream (`ALTER SYSTEM KILL SESSION ... IMMEDIATE`, a restart, a
    dropped connection) or a broken stream means the session is gone, and the
    socket is closed here, without a logoff (#101); the server rolls back what
    the session left. A kill without `IMMEDIATE` shows only at the next call
    (ORA-00028). A connection with a cancel pending gives true: the server's
    answer to it may come now, and the next call reads it. A closed or busy
    connection gives false too, as
    does a fiber-mode one asked from another thread than its own, whose socket
    isn't touched (`ConnectionPool` keeps fiber-mode connections per thread, so
    it never asks so).

    Throws: other exceptions than `DbException` (an interrupted vibe.d task);
    the socket is then closed, since the check may have been cut short.
    +/
    bool idleConnectionAlive() @safe
    {
        import core.atomic : atomicLoad;
        import dbwire.exception : DbException;

        if (state != State.ready || inCall || !onOwnerThread)
            return false; // nothing to check, or not ours to touch (another thread's socket)
        if (atomicLoad(cancelPending))
            return true; // the RESET and ORA-01013 of a late cancel may be what arrived: the next call reads them
        bool sent;
        {
            scope (failure)
            {
                // e.g. an interrupted vibe.d task: the probe may have been cut short (no logoff, as below)
                state = State.closed;
                transport.close();
            }
            try
                sent = reader.reader.buffered > 0 || tns.dataAvailable();
            catch (DbException e)
                sent = true; // a broken stream: as gone as a closed one
        }
        if (!sent)
            return true;
        // no rollback, logoff or EOF (close()): they would wait for answers on a dead or out-of-sync stream
        state = State.closed;
        transport.close();
        return false;
    }

    /++
    DRCP: hands the session back to the server's pool (after rolling back an
    open transaction), keeping its state for the connection class; the next
    call attaches a session again, the same one or another of the class (a
    `ConnectionPool` does this when a connection is returned). Does nothing
    without DRCP or when the session is released already.

    Throws: `ClientException` if the connection is closed or busy;
    `ServerException` if the rollback fails.
    +/
    void releaseSession() @safe
    {
        checkReady();
        if (!options.usesDrcp || sessionReleased)
            return;
        guarded({
            state = State.busy;
            scope (exit)
                if (state == State.busy)
                    state = State.ready;
            if (inTransaction)
            {
                call(seq => buildBareCall(FunctionCode.rollback, seq, negotiatedFieldVersion));
                throwIfError(readResponse(null));
            }
            call(seq => buildSessionRelease(SessionReleaseMode.keep, seq, negotiatedFieldVersion)); // no response
            sessionReleased = true;
            lastCallStatus = 0;
            // the next session may be another one, with another client's attributes: all five go with the
            // call that attaches it (null ones clear the attribute)
            resendEndToEnd();
        });
    }

    /++
    Clears the end-to-end attributes (`clientIdentifier`, `moduleName`,
    `action`, `clientInfo`, `dbOp`); the change goes with the next call. A
    `ConnectionPool` does this when a connection is returned, so the next
    borrower doesn't inherit them.
    +/
    void clearEndToEnd() @safe pure nothrow
    {
        foreach (i, v; endToEnd.values)
            if (v !is null)
                setEndToEnd(cast(EndToEndAttribute) i, null);
    }

    /// DRCP: whether the session is released (`releaseSession`) and not attached again yet.
    @property bool isSessionReleased() const @safe pure nothrow
    {
        return sessionReleased;
    }

    /++
    Logs off and closes the connection (DRCP: ends the session). Calling it again does nothing.

    An open transaction is rolled back first: the server's logoff would commit it (#74). If the rollback fails,
    the connection is closed without logging off, and the server rolls the abandoned transaction back.

    A fiber-mode connection called from another thread than the one that opened it is only marked
    closed: its socket belongs to the other thread's event loop.
    +/
    void close() @safe nothrow
    {
        if (state == State.closed)
            return;
        const wasReady = state == State.ready;
        state = State.closed;
        if (!onOwnerThread)
            return; // the socket can't be touched from here
        try
        {
            if (wasReady)
            {
                if (inTransaction)
                {
                    call(seq => buildBareCall(FunctionCode.rollback, seq, negotiatedFieldVersion));
                    throwIfError(readResponse(null)); // on failure no logoff (below): just the socket closed
                }
                if (!options.usesDrcp)
                {
                    call(seq => buildBareCall(FunctionCode.logoff, seq, negotiatedFieldVersion));
                    readResponse(null);
                }
                else if (!sessionReleased) // DRCP: the session is ended, the pooled server process stays
                    call(seq => buildSessionRelease(SessionReleaseMode.deauthenticate, seq, negotiatedFieldVersion));
                tns.sendEof();
            }
        }
        catch (Exception)
        {
            // the connection is going away anyway
        }
        if (transport !is null)
            transport.close();
    }

    // --- calls and responses ---

    /// ORA-01403: the end of a query's rows.
    package enum uint noMoreRows = 1403;

    // The most rows a response may bring: far more than asked for (`fetchSize`)
    private @property size_t maxRowsPerResponse() const @safe pure nothrow
    {
        return options.fetchSize < 1000 ? 10_000 : options.fetchSize * 10;
    }

    /// ORA-01007 and ORA-00932 on a cached query: its tables changed, parse it again.
    private static bool needsReparse(uint number) @safe pure nothrow @nogc
    {
        return number == 1007 || number == 932;
    }

    /// The cache entry for `sql` (a new, uncached one if it isn't there or is in use).
    private CachedStatement statementFor(string sql, StatementKind kind) @safe
    {
        // after a DRCP release the next session may be another one, without the cached cursors
        if (!sessionReleased)
            if (auto cached = sql in statements)
                if (!cached.inUse)
                    return *cached;
        auto s = new CachedStatement;
        s.sql = sql;
        s.kind = kind;
        s.placeholders = findPlaceholders(sql);
        return s;
    }

    /++
    Keeps `s` (whose cursor is `cursorId`) in the cache, evicting the least
    recently used entry, or replacing an idle entry for the same SQL. Returns
    false if it isn't kept (the cache is full of statements in use, or the
    entry for its SQL is in use): its cursor is then closed when its result is done.
    +/
    private bool cache(CachedStatement s, uint cursorId) @safe
    {
        s.cursorId = cursorId;
        s.lastUse = ++useCounter;
        if (auto old = s.sql in statements)
        {
            if (*old is s)
                return true;
            if (old.inUse)
                return false;
            closeCursorLater(old.cursorId);
            statements[s.sql] = s;
            return true;
        }
        if (statements.length >= options.statementCacheSize)
        {
            CachedStatement oldest;
            foreach (c; statements)
                if (!c.inUse && (oldest is null || c.lastUse < oldest.lastUse))
                    oldest = c;
            if (oldest is null)
                return false;
            closeCursorLater(oldest.cursorId);
            statements.remove(oldest.sql);
        }
        statements[s.sql] = s;
        return true;
    }

    /// Forgets a cached statement and closes its cursor.
    private void uncache(CachedStatement s) @safe nothrow
    {
        if (s.sql in statements && statements[s.sql] is s)
            statements.remove(s.sql);
        closeCursorLater(s.cursorId);
        s.cursorId = 0;
    }

    /++
    The binds of a statement in the order the server expects them (each
    occurrence of a placeholder in SQL, each distinct one in PL/SQL), from
    positional or named parameters.
    +/
    private Parameter[] arrangeBinds(const ref Placeholders ph, StatementKind kind,
            const(Parameter)[] params, out const(string)[] names) @safe
    {

        import std.algorithm.searching : countUntil;
        import std.uni : toUpper;

        size_t named;
        foreach (ref p; params)
            if (p.name.length)
                named++;
        if (!named && params.length == ph.names.length && positionalInOrder(ph, kind))
        {
            // the parameters are the binds, in this order
            names = ph.names; // shared: never changed
            auto binds = new Parameter[params.length];
            foreach (i, ref p; params)
                binds[i] = wireBind(p);
            return binds;
        }
        auto byName = new Parameter[ph.names.length];
        if (named && named != params.length)
            throw new ClientException("Parameters must be all positional or all named");
        if (named)
        {
            auto set = new bool[ph.names.length];
            foreach (ref p; params)
            {
                auto i = ph.names.countUntil(p.name);
                if (i < 0)
                    i = ph.names.countUntil(p.name.toUpper);
                if (i < 0)
                    throw new ClientException("The statement has no placeholder :" ~ p.name);
                byName[i] = p;
                set[i] = true;
            }
            foreach (i, done; set)
                if (!done)
                    throw new ClientException("No value for placeholder :" ~ ph.names[i]);
        }
        else
        {
            if (params.length != ph.names.length)
                throw new ClientException("The statement has " ~ ph.names.length.to!string ~ " placeholders but "
                        ~ params.length.to!string ~ " arguments were given");
            byName[] = params[];
        }
        names = kind == StatementKind.plsql ? ph.names : ph.occurrences;
        auto binds = new Parameter[names.length];
        foreach (i, n; names)
            binds[i] = wireBind(byName[ph.names.countUntil(n)]);
        return binds;
    }

    // A parameter as this server takes it: BOOLEAN as NUMBER before 23ai, VECTOR as text before 23.4, JSON as OSON.
    private Parameter wireBind(Parameter p) @safe
    {
        import oracle.params : asNumberBoolean, asTextVector, asWireJson;

        if (negotiatedFieldVersion < TtcFieldVersion.v23_1)
            p = asNumberBoolean(p);
        if (negotiatedFieldVersion < TtcFieldVersion.v23_4)
            p = asTextVector(p);
        return asWireJson(p, negotiatedFieldVersion);
    }

    /++
    Whether positional parameters are the binds as they are: each placeholder
    occurs once, in order (the usual `VALUES (:1, :2, ...)`).
    +/
    private static bool positionalInOrder(const ref Placeholders ph, StatementKind kind) @safe pure nothrow
    {
        return kind == StatementKind.plsql || ph.occurrences == ph.names;
    }

    /// Whether binds can be sent with the metadata of a parsed cursor: same types, values that fit.
    private static bool fits(const(Parameter)[] cached, Parameter[] binds) @safe pure nothrow
    {
        if (cached.length != binds.length)
            return false;
        foreach (i, ref b; binds)
        {
            if (b.isNull && b.type == OracleType.varchar && b.direction == BindDirection.input)
                b.type = cached[i].type; // an untyped NULL takes the cursor's type
            if (b.type != cached[i].type || b.bufferSize > cached[i].bufferSize || b.direction != cached[i].direction)
                return false;
        }
        return true;
    }

    /// Runs one statement; see `query`.
    private QueryResult run(string sql, const(Parameter)[] params, uint prefetch = 0) @safe
    {
        checkReady();
        Prepared p;
        p = prepare(sql, params, false);
        auto stmt = p.stmt;
        auto result = p.result;
        auto binds = p.binds;
        auto send = p.send;
        guarded({
            state = State.busy;
            scope (failure)
                if (state == State.busy)
                    state = State.ready;
            result.prefetch = prefetch ? prefetch : options.fetchSize;
            auto e = executeStatement(stmt, result, binds, send);
            if (e.number != 0 && e.number != noMoreRows)
            {
                if (!result.keepCursor)
                    closeCursorLater(e.cursorId);
                throwIfError(e);
            }
            finishExecution(result, e);
            if (e.number != 0 && e.number != noMoreRows) // the define failed
            {
                if (!result.keepCursor)
                    closeCursorLater(result.cursorId);
                throwIfError(e);
            }
        });
        if (result.allFetched)
            result.release(); // every row is here: the connection is free
        return result;
    }

    /// After a statement ran: its LOB defines, row count, and what is fetched. Call inside `guarded`.
    private void finishExecution(QueryResult result, ref ErrorInfo e) @safe
    {
        if (result.isQuery && (e.number == 0 || e.number == noMoreRows) && needsDefine(result.columnInfo))
            e = define(result);
        result.rowCount = result.isQuery ? 0 : e.rowCount;
        foreach (c; result.outputCursors)
            if (c !is null && c.columnInfo.length == 0)
                c.allFetched = true; // a NULL cursor
        result.allFetched = e.number == noMoreRows || !result.isQuery;
        if (!databaseZoneKnown)
            foreach (ref c; result.columnInfo)
                if (c.type == OracleType.timestampLtz)
                {
                    loadDatabaseZone();
                    break;
                }
    }

    /// A new pipeline on this connection (see `oracle.pipeline`).
    Pipeline pipeline() @safe
    {
        return new Pipeline(this);
    }

    /// Runs the operations of a pipeline; see `Pipeline.run`.
    package PipelineResult[] runPipeline(const(PipelineOp)[] ops, bool continueOnError) @safe
    {
        import core.atomic : atomicLoad;

        checkReady();
        auto results = new PipelineResult[ops.length];
        if (ops.length == 0)
            return results;
        foreach (i, ref op; ops)
            results[i].sql = op.sql;
        if (!supportsPipelining)
        {
            foreach (i, ref op; ops)
            {
                try
                {
                    if (op.kind == PipelineOpKind.commit)
                    {
                        commit();
                        continue;
                    }
                    auto r = run(op.sql, op.params);
                    readAllRows(r);
                    results[i].rowCount = r.rowCount;
                    results[i].result = r;
                }
                catch (ServerException e)
                {
                    if (!continueOnError)
                        throw e;
                    if (e.sessionLost)
                        throw e; // the session is gone and the connection closed: it ends the pipeline (#75)
                    results[i].error = e;
                }
            }
            return results;
        }

        auto prepared = new Prepared[ops.length];
        foreach (i, ref op; ops)
            if (op.kind != PipelineOpKind.commit)
                prepared[i] = prepare(op.sql, op.params, true);
        ServerException firstError;
        ServerException sessionError; // an error that ended the session: it ends the pipeline (#75)
        guarded({
            state = State.busy;
            scope (failure)
                if (state == State.busy)
                    state = State.ready;
            // the requests: the first one begins the pipeline (with the pending piggybacks)
            const mode = continueOnError ? PipelineMode.continueOnError : PipelineMode.abortOnError;
            auto requests = new ubyte[][ops.length];
            foreach (i, ref op; ops)
            {
                TtcWriter w;
                if (i == 0)
                {
                    putBeginPipeline(w, mode, nextSequence(), negotiatedFieldVersion);
                    if (cursorsToClose.length && !sessionReleased)
                    {
                        putCloseCursors(w, cursorsToClose, nextSequence(), negotiatedFieldVersion);
                        cursorsToClose = null;
                    }
                    if (endToEnd.changed)
                    {
                        putEndToEnd(w, endToEnd, nextSequence(), negotiatedFieldVersion);
                        endToEnd.changed = 0;
                    }
                }
                if (op.kind == PipelineOpKind.commit)
                    w.bytes(buildBareCall(FunctionCode.commit, nextSequence(), negotiatedFieldVersion));
                else
                {
                    const commit = options.autoCommit && prepared[i].stmt.kind != StatementKind.query;
                    const r = parseRequest(prepared[i].stmt, prepared[i].binds, prepared[i].send, commit,
                        options.fetchSize);
                    w.bytes(buildExecute(r, nextSequence(), negotiatedFieldVersion));
                }
                requests[i] = w.data;
            }
            const end = buildEndPipeline(nextSequence(), negotiatedFieldVersion);
            scope (exit)
                tns.inPipeline = false;
            for (;;)
            {
                // as in `call`: a pending cancel is answered first, checked under cancel()'s lock; from the
                // send on, cancel() does nothing (its answer would be taken for a request's)
                writeLock.lock();
                if (atomicLoad(cancelPending))
                {
                    writeLock.unlock();
                    finishCancel();
                    continue;
                }
                scope (exit)
                    writeLock.unlock();
                tns.inPipeline = true;
                foreach (i, request; requests)
                    tns.sendData(request, i == 0 ? DataFlags.beginPipeline : 0, DataFlags.endOfRequest);
                tns.sendData(end);
                break;
            }
            // the responses, one per request, then the end's
            foreach (i, ref op; ops)
            {
                auto result = prepared[i].result;
                const e = readResponse(result);
                if (e.number != 0 && e.number != noMoreRows)
                {
                    auto error = new ServerException(e.number, e.message, e.position);
                    results[i].error = error;
                    if (firstError is null)
                        firstError = error;
                    if (error.sessionLost)
                    {
                        sessionError = error;
                        return; // the server answers no more; no end answer, no follow-up calls
                    }
                    closeCursorLater(e.cursorId);
                    continue;
                }
                if (result is null)
                    continue;
                result.cursorId = e.cursorId;
                result.rowCount = result.isQuery ? 0 : e.rowCount;
                result.allFetched = e.number == noMoreRows || !result.isQuery;
                results[i].rowCount = result.rowCount;
                results[i].result = result;
            }
            try
            {
                throwIfError(readResponse(null));
                tns.inPipeline = false;
                // what the pipeline couldn't do: LOB defines, the database time zone
                foreach (ref r; results)
                    if (r.result !is null)
                    {
                        ErrorInfo e;
                        e.number = r.result.allFetched && r.result.isQuery ? noMoreRows : 0;
                        e.rowCount = r.rowCount;
                        finishExecution(r.result, e);
                        if (e.number != 0 && e.number != noMoreRows)
                            throwIfError(e);
                    }
            }
            catch (ServerException e)
            {
                if (!e.sessionLost)
                    throw e;
                sessionError = e; // after all the operations' answers
            }
        });
        if (sessionError !is null)
        {
            // close, as guarded() does for its own errors, and end the pipeline with the error: as when the
            // connection is lost, operations before it may have run
            state = State.closed;
            if (transport !is null)
                transport.close();
            throw sessionError;
        }
        // the remaining rows of the queries, one after the other; a fetch error is that operation's error
        foreach (ref r; results)
            if (r.result !is null)
            {
                if (firstError !is null && !continueOnError)
                {
                    r.result.close();
                    continue;
                }
                try
                    readAllRows(r.result);
                catch (ServerException e)
                {
                    if (e.sessionLost)
                        throw e; // guarded closed the connection; it ends the pipeline (#75)
                    r.error = e;
                    r.result = null;
                    if (firstError is null)
                        firstError = e;
                }
            }
        if (state == State.busy)
            state = State.ready;
        if (firstError !is null && !continueOnError)
            throw firstError;
        return results;
    }

    /// Reads the remaining rows of a query result into it, which frees the connection.
    private void readAllRows(QueryResult r) @safe
    {
        if (!r.isQuery || r.allFetched)
        {
            r.release();
            return;
        }
        if (state == State.closed) // not State.busy for a closed connection; the rows are missing
        {
            r.release();
            throw new ClientException("The connection is closed");
        }
        state = State.busy;
        auto rows = r.batch;
        scope (exit)
            r.release(); // also after an error: a server error ends the rows, other errors closed the connection
        while (!r.allFetched)
        {
            r.batch = null;
            fetchMore(r);
            rows ~= r.batch;
        }
        r.batch = rows;
    }

    /// A statement ready to run: its cache entry (or a new one), binds, and result.
    private static struct Prepared
    {
        CachedStatement stmt;
        QueryResult result;
        Parameter[] binds;
        bool[] send;
    }

    /// Prepares `sql` with `params`; `fresh`: a new statement, not from the cache.
    private Prepared prepare(string sql, const(Parameter)[] params, bool fresh) @safe
    {
        import std.algorithm.searching : canFind;

        size_t questionMarks;
        const text = rewritePlaceholders(sql, questionMarks);
        const kind = classify(text);
        CachedStatement stmt;
        if (fresh)
        {
            stmt = new CachedStatement;
            stmt.sql = text;
            stmt.kind = kind;
            stmt.placeholders = findPlaceholders(text);
        }
        else
            stmt = statementFor(text, kind);
        const(string)[] names;
        auto binds = arrangeBinds(stmt.placeholders, kind, params, names);
        auto result = new QueryResult(this);
        result.isQuery = kind == StatementKind.query;
        result.isPlsql = kind == StatementKind.plsql;
        result.bindNames = names;
        bool[] send; // empty: every value is sent
        if (kind == StatementKind.dml && stmt.placeholders.returning.length)
        {
            result.returning = new bool[binds.length];
            send = new bool[binds.length];
            send[] = true;
            foreach (i, n; names)
                if (stmt.placeholders.returning.canFind(n))
                {
                    result.returning[i] = true; // its value comes back, none is sent
                    send[i] = false;
                    binds[i].direction = BindDirection.output;
                    binds[i].bufferSize = binds[i].type == OracleType.varchar || binds[i].type == OracleType.raw
                        ? cast(uint) maxBindBytes : binds[i].bufferSize;
                }
        }
        result.binds = binds;
        return Prepared(stmt, result, binds, send);
    }

    /++
    Executes `stmt` once: re-executes its cached cursor when the binds fit,
    else parses it (again). Returns the end-of-call status.
    +/
    private ErrorInfo executeStatement(CachedStatement stmt, QueryResult result, Parameter[] binds, bool[] send) @safe
    {
        const kind = stmt.kind;
        const cacheable = kind != StatementKind.ddl && options.statementCacheSize > 0;
        const commit = options.autoCommit && kind != StatementKind.query;
        if (stmt.cursorId && fits(stmt.binds, binds))
        {
            // a re-execution sends no values for OUT parameters (the first execution sends NULLs);
            // in PL/SQL the server's IO vector says which ones are OUT
            bool[] outValues; // a copy of `send` with the OUT parameters left out, made only when there are some
            foreach (i, ref b; binds)
                if ((i < stmt.directions.length ? stmt.directions[i] : b.direction) == BindDirection.output)
                {
                    if (outValues is null)
                    {
                        outValues = send.length ? send.dup : new bool[binds.length];
                        if (!send.length)
                            outValues[] = true;
                    }
                    outValues[i] = false;
                }
            const values = outValues is null ? send : outValues;
            call(seq => buildReexecute(stmt.cursorId, kind == StatementKind.query, result.prefetch, commit, [
                binds
            ],
            values, seq, negotiatedFieldVersion));
            result.columnInfo = stmt.columns.dup;
            result.directions = stmt.directions;
            result.cursorId = stmt.cursorId;
            auto e = readResponse(result);
            if (!needsReparse(e.number))
            {
                result.keepCursor = true;
                stmt.lastUse = ++useCounter;
                stmt.inUse = kind == StatementKind.query && e.number == 0; // rows remain (not after an error)
                result.statement = stmt;
                return e;
            }
            uncache(stmt); // its tables changed: parse it again
            result.reset();
        }
        else if (stmt.cursorId)
            uncache(stmt); // other bind types: parse it again
        const r = parseRequest(stmt, binds, send, commit, result.prefetch);
        call(seq => buildExecute(r, seq, negotiatedFieldVersion));
        auto e = readResponse(result);
        result.cursorId = e.cursorId;
        if (cacheable && e.cursorId && (e.number == 0 || e.number == noMoreRows))
        {
            stmt.binds = binds.dup;
            stmt.columns = result.columnInfo.dup;
            stmt.directions = result.directions;
            stmt.inUse = kind == StatementKind.query && e.number != noMoreRows;
            if (cache(stmt, e.cursorId))
            {
                result.keepCursor = true;
                result.statement = stmt;
            }
            else
                stmt.inUse = false;
        }
        return e;
    }

    /// The EXECUTE that parses and runs `stmt` with `binds` (fetching the first rows of a query).
    private ExecuteRequest parseRequest(CachedStatement stmt, Parameter[] binds, bool[] send, bool commit,
            uint prefetch) @safe
    {
        const kind = stmt.kind;
        ExecuteRequest r;
        r.sql = stmt.sql;
        r.options = ExecuteOption.parse | ExecuteOption.execute;
        r.binds = binds;
        if (binds.length)
        {
            r.options |= ExecuteOption.bind;
            r.rows = [binds];
            r.sendValue = send;
        }
        if (kind == StatementKind.plsql)
        {
            r.flags = ExecuteFlag.implicitResultSet;
            if (binds.length)
                r.options |= ExecuteOption.plsqlBind;
        }
        else
            r.options |= ExecuteOption.notPlsql;
        if (kind == StatementKind.query)
        {
            r.options |= ExecuteOption.fetch;
            r.prefetchRows = prefetch;
            r.isQuery = true;
        }
        else
        {
            r.executions = 1;
            if (commit)
                r.options |= ExecuteOption.commit;
        }
        return r;
    }

    /// Whether a query's columns need a define: LOBs not defined yet.
    private static bool needsDefine(const(ColumnInfo)[] columns) @safe pure nothrow
    {
        foreach (ref c; columns)
            if ((c.isLob || c.type == OracleType.json || c.type == OracleType.vector) && c.fetchType == 0)
                return true;
        return false;
    }

    /++
    Defines the columns of a query with LOB columns (CLOB and NCLOB as LONG,
    BLOB as LONG RAW: their contents come with the rows; or as locators with
    `lobLocators`; BFILE always as locators) and fetches the first rows: the
    server sends no rows for such queries until they are defined.
    +/
    private ErrorInfo define(QueryResult result) @safe
    {
        foreach (ref c; result.columnInfo)
        {
            if (c.type == OracleType.clob)
                c.fetchType = options.lobLocators ? OracleType.clob : OracleType.long_;
            else if (c.type == OracleType.blob)
                c.fetchType = options.lobLocators ? OracleType.blob : OracleType.longRaw;
            else if (c.type == OracleType.bfile || c.type == OracleType.json || c.type == OracleType.vector)
                c.fetchType = c.type; // BFILE: locators; JSON, VECTOR: their images
        }
        ExecuteRequest r;
        r.cursorId = result.cursorId;
        r.options = ExecuteOption.define | ExecuteOption.notPlsql;
        r.executions = result.prefetch;
        r.prefetchRows = result.prefetch;
        r.isQuery = true;
        r.defines = result.columnInfo;
        call(seq => buildExecute(r, seq, negotiatedFieldVersion));
        auto e = readResponse(result);
        if (result.statement !is null)
        {
            result.statement.columns = result.columnInfo.dup;
            result.statement.inUse = e.number == 0; // rows remain (not after an error)
        }
        return e;
    }

    /++
    Runs a LOB operation (see `oracle.lob`). Allowed while a query result is
    open: LOBs are read while their rows are.
    +/
    package LobResponse lobOperation(scope const ref LobRequest q, ulong lobLease) @safe
    {
        if (state == State.closed)
            throw new ClientException("The connection is closed");
        if (lobLease != lease)
            throw new ClientException("The LOB was fetched or created before the pooled connection was returned");
        LobResponse response;
        guarded({
            const wasReady = state == State.ready;
            state = State.busy;
            scope (exit)
                if (wasReady && state == State.busy)
                    state = State.ready;
            call(seq => buildLobOperation(q, seq, negotiatedFieldVersion));
            for (;;)
            {
                const type = reader.u8();
                switch (type)
                {
                case MessageType.lobData:
                    if (response.data.length >= options.maxValueLength)
                        throw new ProtocolException(
                            "A LOB value longer than " ~ to!string(options.maxValueLength)
                            ~ " bytes");
                    const piece = reader.clr(options.maxValueLength - response.data.length);
                    response.data = response.data.length ? response.data ~ piece : piece;
                    break;
                case MessageType.parameter:
                    // the locator, then echoes of what was sent: the character set, the amount, the NULL-LOB flag
                    response.locator = reader.bytes(q.locator.length);
                    if (q.charset)
                        reader.ub2();
                    if (q.withAmount)
                        response.amount = reader.ub8();
                    if (q.nullLobPointer)
                        response.flag = reader.u8() != 0;
                    break;
                case MessageType.warning:
                    skipWarning(reader);
                    break;
                case MessageType.serverSidePiggyback:
                    serverPiggyback();
                    break;
                case MessageType.status:
                    reader.ub4();
                    reader.ub2(); // end-to-end sequence number
                    checkResponseEnd();
                    return;
                case MessageType.error:
                    const e = readErrorInfo(reader, serverFieldVersion);
                    checkResponseEnd();
                    throwIfError(e);
                    return;
                default:
                    throw new ProtocolException("Unexpected message type " ~ to!string(type) ~ " in a LOB response");
                }
            }
        });
        return response;
    }

    /++
    Creates a temporary LOB (`OracleType.clob` or `OracleType.blob`; an
    NCLOB with `national`), to write and then bind as a parameter. Free it
    with `Lob.free` when done (the server frees it at the session's end).

    Throws: `ClientException` for other types; `ServerException` for server errors.
    +/
    Lob createLob(OracleType type, bool national = false) @safe
    {
        if (type != OracleType.clob && type != OracleType.blob)
            throw new ClientException("Temporary LOBs are CLOBs or BLOBs");
        checkReady();
        const form = type == OracleType.blob ? CharsetForm.none : national ? CharsetForm.nchar : CharsetForm.implicit;
        LobRequest q;
        q.operation = LobOperation.createTemporary;
        q.locator = new ubyte[40];
        q.destinationLength = 10; // duration: the session
        q.sourceOffset = form == CharsetForm.none ? 1 : form;
        q.destinationOffset = type;
        q.charset = CharsetId.al32utf8;
        q.nullLobPointer = true;
        const r = lobOperation(q, lease);
        return new Lob(this, lease, type, form, r.locator);
    }

    /// Array DML; see `execMany`.
    private BatchResult runMany(string sql, const(Parameter[])[] rows, bool batchErrors) @safe
    {
        checkReady();
        size_t questionMarks;
        const text = rewritePlaceholders(sql, questionMarks);
        const kind = classify(text);
        if (kind == StatementKind.query || kind == StatementKind.ddl)
            throw new ClientException("execMany runs DML statements and PL/SQL blocks");
        BatchResult batch;
        if (rows.length == 0)
            return batch;
        auto stmt = statementFor(text, kind);
        if (stmt.placeholders.returning.length)
            throw new ClientException("execMany doesn't support RETURNING INTO");
        // the binds of each row; positional ones in placeholder order are taken over into one array
        auto arranged = new Parameter[][rows.length];
        const width = stmt.placeholders.names.length;
        const inOrder = positionalInOrder(stmt.placeholders, kind);
        auto slab = inOrder ? new Parameter[rows.length * width] : null;
        foreach (r, row; rows)
        {
            bool positional = inOrder && row.length == width;
            foreach (ref p; row)
                positional = positional && p.name.length == 0;
            if (positional)
            {
                auto binds = slab[r * width .. (r + 1) * width];
                foreach (i, ref p; row)
                    binds[i] = wireBind(p);
                arranged[r] = binds;
            }
            else
            {
                const(string)[] names;
                arranged[r] = arrangeBinds(stmt.placeholders, kind, row, names);
            }
        }
        // one type per bind (NULLs take the others' type), the largest size
        auto binds = arranged[0].dup;
        foreach (row; arranged[1 .. $])
            foreach (i, ref p; row)
            {
                if (p.isNull && p.type == OracleType.varchar)
                    continue;
                if (binds[i].isNull && binds[i].type == OracleType.varchar)
                    binds[i].type = p.type;
                else if (p.type != binds[i].type)
                    throw new ClientException("Bind " ~ (i + 1).to!string ~ " has different types in different rows");
                if (p.bufferSize > binds[i].bufferSize)
                    binds[i].bufferSize = p.bufferSize;
            }
        foreach (ref b; binds)
            if (b.direction != BindDirection.input)
                throw new ClientException("execMany doesn't support OUT parameters");
        guarded({
            state = State.busy;
            scope (exit)
                if (state == State.busy)
                    state = State.ready;
            const cacheable = options.statementCacheSize > 0;
            ExecuteRequest r;
            r.options = ExecuteOption.execute | ExecuteOption.bind;
            if (stmt.cursorId && fits(stmt.binds, binds))
                r.cursorId = stmt.cursorId; // parsed already
            else
            {
                if (stmt.cursorId)
                    uncache(stmt);
                r.options |= ExecuteOption.parse;
                r.sql = stmt.sql;
            }
            r.options |= kind == StatementKind.plsql ? ExecuteOption.plsqlBind : ExecuteOption.notPlsql;
            if (batchErrors)
                r.options |= ExecuteOption.batchErrors;
            if (options.autoCommit)
                r.options |= ExecuteOption.commit;
            r.executions = cast(uint) arranged.length;
            r.binds = binds;
            r.rows = arranged;
            r.dmlRowCounts = kind == StatementKind.dml;
            if (r.dmlRowCounts)
                r.flags = ExecuteFlag.dmlRowCounts;
            auto result = new QueryResult(this);
            result.dmlRowCounts = r.dmlRowCounts;
            call(seq => buildExecute(r, seq, negotiatedFieldVersion));
            auto e = readResponse(result);
            batch.rowCounts = result.rowCounts;
            batch.rowCount = e.rowCount;
            if (cacheable && e.cursorId && (e.number == 0 || (e.number == 24_381 && batchErrors)))
            {
                stmt.binds = binds;
                if (!cache(stmt, e.cursorId))
                    closeCursorLater(e.cursorId);
            }
            else if (e.cursorId != stmt.cursorId)
                closeCursorLater(e.cursorId);
            if (e.number == 24_381 && batchErrors)
                batch.errors = e.batchErrors;
            else
                throwIfError(e);
        });
        return batch;
    }

    /++
    Reads DBTIMEZONE: WITH LOCAL TIME ZONE values travel in the database time
    zone, and the client shows them in the session time zone. Read once, when
    a result first has such a column (another cursor may be open meanwhile).
    +/
    private void loadDatabaseZone() @safe
    {
        auto zone = new QueryResult(this);
        zone.prefetch = 1;
        ExecuteRequest r;
        r.sql = "SELECT DBTIMEZONE FROM dual";
        r.options = ExecuteOption.parse | ExecuteOption.execute | ExecuteOption.fetch | ExecuteOption.notPlsql;
        r.prefetchRows = 1;
        r.isQuery = true;
        call(seq => buildExecute(r, seq, negotiatedFieldVersion));
        const e = readResponse(zone);
        closeCursorLater(e.cursorId);
        if (e.number != 0 && e.number != noMoreRows)
            throwIfError(e);
        if (zone.batch.length && zone.batch[0].length && zone.batch[0][0]!is null)
            databaseZone = zoneOf(cast(string) zone.batch[0][0]);
        databaseZoneKnown = true;
    }

    /// Fetches the next batch of `result`'s rows.
    package void fetchMore(QueryResult result) @safe
    {
        if (state != State.busy)
            throw new ClientException("The connection is closed");
        guarded({
            if (result.needsExecuteFetch)
            {
                // the first fetch of a child cursor (implicit result, REF cursor)
                ExecuteRequest r;
                r.cursorId = result.cursorId;
                r.options = ExecuteOption.fetch | ExecuteOption.notPlsql;
                r.prefetchRows = options.fetchSize;
                r.executions = options.fetchSize;
                r.isQuery = true;
                call(seq => buildExecute(r, seq, negotiatedFieldVersion));
                result.needsExecuteFetch = false;
            }
            else
                call(seq => buildFetch(result.cursorId, options.fetchSize, seq, negotiatedFieldVersion));
            const e = readResponse(result);
            if (e.number == noMoreRows)
                result.allFetched = true;
            else if (e.number != 0)
            {
                result.allFetched = true;
                throwIfError(e);
            }
        });
    }

    /// A child result that was never fetched is closed: its cursor goes with the next call.
    package void closeChild(uint cursorId) @safe nothrow
    {
        closeCursorLater(cursorId);
    }

    /// A child result (implicit result, REF cursor) starts fetching: it holds the connection.
    package void beginChild() @safe
    {
        checkReady();
        state = State.busy;
    }

    /// Called by a result when it is done: its cursor is kept (cached) or closed with the next call.
    package void release(QueryResult r) @safe nothrow
    {
        if (r.keepCursor && r.statement !is null && r.statement.cursorId == r.cursorId)
            r.statement.inUse = false;
        else
            closeCursorLater(r.cursorId);
        if (state == State.busy)
            state = State.ready;
    }

    private void closeCursorLater(uint cursorId) @safe nothrow
    {
        if (cursorId != 0)
            cursorsToClose ~= cursorId;
    }

    private void bareCall(FunctionCode code) @safe
    {
        checkReady();
        guarded({
            state = State.busy;
            scope (exit)
                if (state == State.busy)
                    state = State.ready;
            call(seq => buildBareCall(code, seq, negotiatedFieldVersion));
            throwIfError(readResponse(null));
        });
    }

    private ubyte nextSequence() @safe pure nothrow @nogc
    {
        lastSequence = lastSequence == 255 ? 1 : cast(ubyte)(lastSequence + 1);
        return lastSequence;
    }

    /// Sends a call, preceded by the pending close-cursors piggyback.
    private void call(scope ubyte[]delegate(ubyte sequence) @safe build) @safe
    {
        import core.atomic : atomicLoad;

        callRunning = false; // (a pending cancel's answer, read below, isn't this call's)
        const closeCursors = cursorsToClose.length && !sessionReleased; // released: they may be another session's
        ubyte[] request;
        if (closeCursors || endToEnd.changed)
        {
            // the piggybacks first (they take the sequence numbers before the call's)
            TtcWriter w;
            if (closeCursors)
            {
                putCloseCursors(w, cursorsToClose, nextSequence(), negotiatedFieldVersion);
                cursorsToClose = null;
            }
            if (endToEnd.changed)
            {
                putEndToEnd(w, endToEnd, nextSequence(), negotiatedFieldVersion);
                endToEnd.changed = 0;
            }
            w.bytes(build(nextSequence()));
            request = w.data;
        }
        else
            request = build(nextSequence()); // sent as built
        for (;;)
        {
            // a cancel sent between two calls is answered first; checked under the lock cancel() takes, so
            // that one can't slip in after the check and interrupt this call instead
            writeLock.lock();
            if (!atomicLoad(cancelPending))
            {
                scope (exit)
                    writeLock.unlock();
                tns.sendData(request);
                callRunning = inCall; // not the login's calls (`connectTo` runs outside `guarded`)
                timedOut = false;
                awaitingAck = false;
                currentCallTimeout = callTimeoutValue;
                timeoutLeft = currentCallTimeout;
                return;
            }
            writeLock.unlock();
            finishCancel();
        }
    }

    /++
    After a cancel: the server answers every INTERRUPT with a reset and an
    ORA-01013 error, which may come after the response of the call it
    interrupted. Reads it, unless the response just read was it. With
    `inResponse`, `response` is the call's response: one that ended without
    the reset is complete (the call ran to its end before the server saw the
    cancel). With `keepResponse` it is returned and the ORA-01013 that follows
    is dropped (#76); otherwise (a user's cancel of a query with rows left)
    the ORA-01013 is returned, so the query stops.
    +/
    private ErrorInfo finishCancel(ErrorInfo response = ErrorInfo.init, bool inResponse = false,
            bool keepResponse = false) @safe
    {
        import core.atomic : atomicStore;

        atomicStore(cancelPending, false);
        if (inResponse && tns.takeBreak())
            return response; // the reset came during the response: it ended with the error
        for (;;)
        {
            const type = reader.u8();
            if (type == MessageType.error)
            {
                auto e = readErrorInfo(reader, serverFieldVersion);
                checkResponseEnd();
                tns.takeBreak();
                if (inResponse && keepResponse)
                {
                    timedOut = false; // the call's result counts: no timeout either
                    return response;
                }
                return e;
            }
            if (type == MessageType.status)
            {
                ErrorInfo e;
                e.callStatus = reader.ub4();
                reader.ub2(); // end-to-end sequence number
                continue;
            }
            if (type == MessageType.parameter)
                readReturnParameters(reader, false);
            else if (type == MessageType.serverSidePiggyback)
                serverPiggyback();
            else if (type == MessageType.warning)
                skipWarning(reader);
            else
                throw new ProtocolException("Unexpected message type " ~ to!string(type) ~ " after a cancel");
        }
    }

    /++
    Reads a response up to its end (an ERROR or STATUS message): rows, OUT
    values, implicit results and row counts go to `result` if it is not null.
    +/
    private ErrorInfo readResponse(QueryResult result) @safe
    {
        import core.atomic : atomicLoad;

        immutable(ubyte)[] bitVector;
        for (;;)
        {
            const type = reader.u8();
            switch (type)
            {
            case MessageType.describeInfo:
                if (result is null)
                    throw new ProtocolException("Unexpected column metadata in the server's response");
                const before = result.columnInfo.length;
                result.columnInfo = readDescribeInfo(reader, negotiatedFieldVersion);
                if (result.lastRow !is null && result.columnInfo.length != before)
                    throw new ProtocolException("The server changed the number of columns of a result");
                break;
            case MessageType.rowHeader:
                const bits = readRowHeader(reader);
                if (bits.length)
                    bitVector = bits;
                break;
            case MessageType.bitVector:
                if (result is null)
                    throw new ProtocolException("Unexpected bit vector in the server's response");
                bitVector = readBitVector(reader, result.columnInfo.length);
                break;
            case MessageType.rowData:
                if (result is null)
                    throw new ProtocolException("Unexpected row in the server's response");
                if (result.hasOutputs)
                    readOutputs(result);
                else
                    readRow(result, bitVector);
                bitVector = null;
                break;
            case MessageType.ioVector:
                const directions = readIoVector(reader);
                if (result !is null)
                    result.directions = directions;
                break;
            case MessageType.parameter:
                const counts = readReturnParameters(reader, result !is null && result.dmlRowCounts);
                if (result !is null && counts.length)
                    result.rowCounts = counts.dup;
                break;
            case MessageType.implicitResultSet:
                foreach (c; readImplicitResults(reader, negotiatedFieldVersion))
                    if (result !is null)
                        result.implicit ~= childResult(c);
                break;
            case MessageType.flushOutBinds:
                writeLock.lock();
                scope (exit)
                    writeLock.unlock();
                tns.sendData([MessageType.flushOutBinds]);
                break;
            case MessageType.warning:
                skipWarning(reader);
                break;
            case MessageType.serverSidePiggyback:
                serverPiggyback();
                break;
            case MessageType.status:
                ErrorInfo e;
                e.callStatus = reader.ub4();
                reader.ub2(); // end-to-end sequence number
                lastCallStatus = e.callStatus;
                checkResponseEnd();
                return atomicLoad(cancelPending) ? finishCancel(e, true, keepAfterCancel(result, e)) : e;
            case MessageType.error:
                auto e = readErrorInfo(reader, serverFieldVersion);
                lastCallStatus = e.callStatus;
                checkResponseEnd();
                return atomicLoad(cancelPending) ? finishCancel(e, true, keepAfterCancel(result, e)) : e;
            default:
                throw new ProtocolException("Unexpected message type " ~ to!string(type) ~ " in the server's response");
            }
        }
    }

    /++
    Whether a call's complete response counts although a cancel followed it:
    always for the call timeout's cancel (the round trip ended in time), and
    for a user's cancel unless the response leaves rows of a query to fetch
    (the cancel then stops the query, as it would have a moment earlier).
    +/
    private bool keepAfterCancel(const QueryResult result, const ref ErrorInfo e) const @safe pure nothrow @nogc
    {
        return timedOut || result is null || !result.isQuery || e.number != 0;
    }

    /// A result for a child cursor (implicit result, REF cursor).
    private QueryResult childResult(ChildCursor c) @safe
    {
        auto r = new QueryResult(this);
        r.columnInfo = c.columns;
        r.cursorId = c.cursorId;
        r.isQuery = true;
        r.child = true;
        r.needsExecuteFetch = true;
        return r;
    }

    /++
    Reads the values of OUT and IN OUT binds (after an IO_VECTOR) and of
    `RETURNING ... INTO` binds (a row count, then the values).
    +/
    private void readOutputs(QueryResult result) @safe
    {
        if (result.outputData.length != result.binds.length)
            result.outputData = new immutable(ubyte)[][][result.binds.length];
        if (result.outputCursors.length != result.binds.length)
            result.outputCursors = new QueryResult[result.binds.length];
        foreach (i, ref b; result.binds)
        {
            const isReturning = i < result.returning.length && result.returning[i];
            if (!isReturning && !(i < result.directions.length && (result.directions[i] & BindDirection.output)))
                continue;
            const count = isReturning ? reader.ub4() : 1;
            if (count > 1_000_000)
                throw new ProtocolException("Invalid RETURNING row count");
            foreach (_; 0 .. count)
            {
                if (b.type == OracleType.cursor)
                {
                    result.outputCursors[i] = childResult(readRefCursor(reader, negotiatedFieldVersion));
                    result.outputData[i] ~= null;
                }
                else
                {
                    const column = bindColumn(b, result.bindNames[i]);
                    result.outputData[i] ~= readColumnValue(reader, column, options.maxValueLength);
                }
                reader.sb(4); // the value's actual length (or an indicator)
            }
        }
    }

    /++
    After the last message of a response (ERROR or STATUS): the END_OF_RESPONSE
    message when the server sends them (and `functionCall`), then nothing may
    follow (a mistake in a message layout shows here).
    +/
    private void checkResponseEnd(bool functionCall = true) @safe
    {
        if (functionCall && tns.endOfResponse)
        {
            const type = reader.u8();
            if (type != MessageType.endOfResponse)
                throw new ProtocolException("Expected the end of the response, not message type " ~ to!string(type));
        }
        if (reader.reader.buffered != 0 || tns.unread != 0)
            throw new ProtocolException("The server's response continues after its end");
    }

    private void readRow(QueryResult result, scope const(ubyte)[] bitVector) @safe
    {
        const columns = result.columnInfo;
        // a response brings at most the rows asked for (the fetch size, or 1); this cap is far above that
        // and bounds what a response of empty or repeated columns can make the client allocate
        if (result.batch.length >= maxRowsPerResponse)
            throw new ProtocolException("Too many rows in one response");
        const previous = result.batch.length ? result.batch[$ - 1] : null;
        if ((previous !is null && previous.length != columns.length)
                || (result.lastRow !is null && result.lastRow.length != columns.length))
            throw new ProtocolException("A row with another number of columns than the result's");
        // the rows' value arrays come from one slab per fetch, the batch is sized for a fetch (of the rows a
        // response brings: `prefetch` with the execution, `fetchSize` later)
        const width = columns.length;
        const fetched = result.lastRow is null && result.prefetch ? result.prefetch : options.fetchSize;
        const rows = fetched ? fetched : 1;
        if (result.batch.length == 0)
            result.batch.reserve(rows);
        if (result.rowSlab.length < width)
            result.rowSlab = new immutable(ubyte)[][](width * rows);
        auto row = result.rowSlab[0 .. width];
        result.rowSlab = result.rowSlab[width .. $];
        foreach (i, ref c; columns)
        {
            if (columnSent(bitVector, i))
                row[i] = readColumnValue(reader, c, options.maxValueLength);
            else if (previous !is null)
                row[i] = previous[i];
            else if (result.lastRow !is null)
                row[i] = result.lastRow[i];
            else
                throw new ProtocolException("A repeated column value without a previous row");
        }
        result.batch ~= row;
        result.lastRow = row;
    }

    private void throwIfError(const ErrorInfo e) @safe
    {
        if (timedOut && errorCause(e.number, e.message) == 1013) // also under ORA-00604 (#105)
        {
            timedOut = false;
            throw new StatementTimeoutException(e.message, currentCallTimeout.toString());
        }
        if (e.number != 0)
            throw new ServerException(e.number, e.message, e.position);
    }

    /// The column metadata of an OUT bind, for reading its value.
    package static ColumnInfo bindColumn(const ref Parameter b, string name) @safe pure nothrow
    {
        import oracle.protocol.negotiate : CharsetId;

        ColumnInfo c;
        c.name = name;
        c.type = b.type;
        c.bufferSize = b.bufferSize ? b.bufferSize : 1;
        c.maxSize = b.bufferSize;
        if (b.isText)
        {
            c.charsetId = CharsetId.al32utf8;
            c.charsetForm = CharsetForm.implicit;
        }
        c.precision = 9;
        c.scale = 9;
        c.nullable = true;
        return c;
    }

    /++
    Runs `action`. A `ServerException` leaves the connection usable (the
    response was read to its end), unless it ends the session (`sessionLost`,
    e.g. ORA-00028); any other exception means the stream is in an unknown
    state. In both cases the connection is closed.
    +/
    package void guarded(scope void delegate() @safe action) @safe
    {
        // before anything changes: the socket of a fiber-mode connection belongs to its thread's event loop,
        // and another task's call may be waiting for its response
        checkThread();
        if (inCall)
            throw new ClientException("Another call is in progress on this connection");
        inCall = true;
        bool usable; // the response was read to its end (also a ServerException)
        scope (exit)
        {
            inCall = false;
            callRunning = false;
            if (!usable) // any other exception, or an Error: the stream is in an unknown state
            {
                state = State.closed;
                if (transport !is null)
                    transport.close();
            }
        }
        try
            action();
        catch (ServerException e)
        {
            usable = !e.sessionLost; // e.g. ORA-00028: the session is gone, so close the connection (#75)
            throw e;
        }
        usable = true;
    }

    package void checkReady() const @safe
    {
        if (state == State.closed)
            throw new ClientException("The connection is closed");
        checkThread();
        if (state == State.busy || inCall)
            throw new ClientException("The connection is busy: read or close the previous query result first");
    }

    // A fiber-mode connection is used from the thread that opened it; its socket belongs to that event loop.
    private void checkThread() const @safe
    {
        if (!onOwnerThread)
            throw new ClientException(
                    "A fiber-mode connection was used from a thread other than the one that opened it");
    }

    private bool onOwnerThread() const @safe nothrow
    {
        return owner is null || Thread.getThis() is owner;
    }

    /++
    Reads a server-side piggyback. A session return comes with the first call
    after a DRCP release: if the server attached another session, the cached
    cursors (of the old one) are gone.
    +/
    private void serverPiggyback() @safe
    {
        const ret = readServerPiggyback(reader);
        if (!ret.present)
            return;
        if (ret.changed && sessionReleased)
        {
            statements = null;
            cursorsToClose = null;
        }
        sessionReleased = false;
        setSessionValue("AUTH_SESSION_ID", ret.sessionId.to!string);
        setSessionValue("AUTH_SERIAL_NUM", ret.serialNumber.to!string);
    }

    private void setSessionValue(string key, string value) @safe pure nothrow
    {
        foreach (ref kv; sessionValues)
            if (kv.key == key)
            {
                kv.value = value;
                return;
            }
        sessionValues ~= KeyValue(key, value);
    }

    private string sessionValue(string key) const @safe pure nothrow
    {
        foreach (kv; sessionValues)
            if (kv.key == key)
                return kv.value;
        return null;
    }

    private uint sessionNumber(string key) const @safe pure
    {
        import std.conv : ConvException;

        try
            return sessionValue(key).to!uint;
        catch (ConvException)
            return 0;
    }

    // --- connecting ---

    private void connect() @safe
    {
        if (options.secure)
            tlsOptions = options.effectiveTls(); // configuration errors before any connection is made
        backend = backendFor(options.ioMode);
        writeLock = backend.newLock();
        if (backend.name == "vibe")
            owner = Thread.getThis();

        void tryHost(HostPort endpoint) @safe
        {
            connectTo(endpoint);
        }

        connectFirst(orderHosts(options.endpoints, options.hostSelection), &tryHost, "Oracle Database");
    }

    /++
    After an ACCEPT for a CONNECT that offered out-of-band breaks: turns them on
    when the server accepts them, and runs the check when it asks for it (an
    urgent byte, then a RESET marker; the server answers nothing). #80

    Returns: whether the check was sent.
    +/
    private bool enableOob(UrgentDataTransport urgent, const Accept a) @safe
    {
        import core.atomic : atomicStore;

        if (!acceptsOob(a))
            return false;
        urgentTransport = urgent;
        atomicStore(tns.oob, true);
        if (!wantsOobCheck(a))
            return false;
        if (!urgent.sendUrgent('!'))
            throw new ConnectionException("The out-of-band check couldn't be sent");
        tns.sendMarker(MarkerType.reset);
        return true;
    }

    private Transport open(HostPort endpoint) @safe
    {
        auto raw = options.transportFactory !is null ? options.transportFactory(endpoint.host, endpoint.port,
                options.connectTimeout) : backend.connect(endpoint.host, endpoint.port, options.connectTimeout);
        raw.setTimeouts(options.connectTimeout, options.connectTimeout);
        if (!options.secure)
            return raw;
        const tls = tlsOptions;
        TlsTransport secure;
        try
            secure = new TlsTransport(raw, backend, TlsContext.client(tls), endpoint.host, tls, options.connectTimeout);
        catch (Exception e)
        {
            raw.close();
            throw e;
        }
        if (options.serverCertDn.length && !tls.skipVerify)
        {
            const subject = secure.peerSubject;
            if (!sameDistinguishedName(subject, options.serverCertDn))
            {
                secure.close();
                throw new ConnectionException("The server certificate's subject '" ~ subject
                        ~ "' is not the expected '" ~ options.serverCertDn ~ "' (SSL_SERVER_CERT_DN)");
            }
        }
        return secure;
    }

    private void connectTo(HostPort endpoint) @safe
    {
        import oracle : oracleClientName;

        state = State.busy;
        scope (failure)
        {
            state = State.closed;
            if (transport !is null)
                transport.close();
        }
        lastSequence = 0;
        cursorsToClose = null;
        statements = null;
        sessionReleased = false;
        const program = options.program.length ? options.program : programName();
        const machine = options.machine.length ? options.machine : machineName();
        const osUser = options.osUser.length ? options.osUser : userName();
        string connectData = options.connectDescriptor(endpoint, program, machine, osUser);
        ubyte connectFlags;
        bool oobChecked; // the out-of-band check was sent (a network that drops urgent data then hangs)

        // the listener: CONNECT until ACCEPT, following redirects
        foreach (attempt; 0 .. 10)
        {
            transport = open(endpoint);
            tns = new TnsStream(transport);
            tns.beforeRead = &awaitResponseData;
            tns.writeLock = writeLock; // the RESET of a reset handshake never overtakes a cancel's INTERRUPT (#80)
            // out-of-band breaks: offered only when asked for and the transport can send urgent data (#80)
            auto urgent = options.oob ? cast(UrgentDataTransport) transport : null;
            const offerOob = urgent !is null && urgent.canSendUrgent;
            tns.writePackets(buildConnect(connectData, options.sdu, TnsVersion.endOfResponse, connectFlags, offerOob));
            auto p = tns.readPacket();
            foreach (resend; 0 .. 10)
            {
                if (p.type != PacketType.resend)
                    break;
                tns.writePackets(buildConnect(connectData, options.sdu, TnsVersion.endOfResponse, connectFlags,
                        offerOob));
                p = tns.readPacket();
            }
            if (p.type == PacketType.resend)
                throw new ProtocolException("The listener keeps asking to resend the connect packet");
            if (p.type == PacketType.accept)
            {
                const a = parseAccept(p.bytes);
                if (a.tnsVersion < TnsVersion.minAccepted)
                    throw new ConnectionException("The server's protocol version " ~ to!string(
                            a.tnsVersion)
                            ~ " is too old (Oracle Database 12.1 or later is needed)");
                if (a.flags0 & nsiNaRequired)
                    throw new ConnectionException("The server requires Oracle Native Network Encryption, which is"
                            ~ " not supported; use TLS (TCPS) instead");
                tns.largeLengths = true;
                tns.sdu = a.sdu < 512 ? 512 : a.sdu > maxSdu ? maxSdu : a.sdu;
                // 23ai ends every response with END_OF_RESPONSE when offered (needed for pipelining)
                tns.endOfResponse = a.tnsVersion >= TnsVersion.endOfResponse
                    && (a.flags2 & AcceptFlags2.hasEndOfResponse) != 0;
                if (offerOob)
                    oobChecked = enableOob(urgent, a);
                break;
            }
            if (p.type == PacketType.refuse)
            {
                string text;
                const code = parseRefuse(p.bytes, text);
                throw new ConnectionException(refuseMessage(code, text));
            }
            if (p.type != PacketType.redirect)
                throw new ProtocolException("Unexpected TNS packet type " ~ to!string(p.type) ~ " from the listener");
            immutable(ubyte)[] following;
            if (redirectDataFollows(p.bytes))
                following = tns.readPacket().bytes;
            string address, newData;
            parseRedirect(p.bytes, following, address, newData);
            transport.close();
            endpoint = redirectEndpoint(address, endpoint);
            if (newData.length)
                connectData = newData;
            connectFlags = PacketFlags.redirect;
            if (attempt == 9)
                throw new ConnectionException("Too many redirects from the listener");
        }
        reader = TtcReader(new BufferedReader(tns), new StringArena); // values share the arena's buffers

        // negotiation
        tns.sendData(buildProtocolMessage(oracleClientName));
        try
            serverInfo = readProtocolResponse(reader);
        catch (ConnectionException e)
        {
            if (!oobChecked)
                throw e;
            enum hint = " (after the out-of-band check: a network that drops TCP urgent data, such as Docker's proxy"
                ~ " for published ports, makes the server wait; connect without oob=true)";
            throw new ConnectionException(e.msg ~ hint, e);
        }
        serverFieldVersion = serverInfo.compileCaps.length > Cap.fieldVersion ? serverInfo
            .compileCaps[Cap.fieldVersion] : 0;
        negotiatedFieldVersion = serverFieldVersion < clientFieldVersion ? serverFieldVersion : clientFieldVersion;
        if (negotiatedFieldVersion < TtcFieldVersion.v12_1)
            throw new ConnectionException("The server's TTC field version " ~ to!string(
                    serverFieldVersion)
                    ~ " is too old (Oracle Database 12.1 or later is needed)");
        tns.sendData(buildDataTypesMessage(tns.endOfResponse));
        readDataTypesResponse(reader);
        checkResponseEnd(false); // negotiation messages have no END_OF_RESPONSE

        // O5LOGON
        import std.algorithm.searching : all;
        import std.ascii : isAlphaNum;

        if (!options.sessionTimeZone.all!(c => isAlphaNum(c) || c == '+' || c == '-' || c == ':' || c == '/'
                || c == '_'))
            throw new ClientException("Invalid session time zone '" ~ options.sessionTimeZone ~ "'");
        ClientDetails details;
        details.terminal = options.terminal;
        details.program = program;
        details.machine = machine;
        details.pid = to!string(processId());
        details.osUser = osUser;
        string login, proxyClient;
        options.loginUsers(login, proxyClient);
        call(seq => buildPhase1(login, details, seq, negotiatedFieldVersion));
        const phase1 = readAuthResponse();
        const keys = deriveKeys(phase1, options.password, (size_t n) @safe => randomBytes(n));
        // DRCP: the connection class, and the purity (a single connection gets a fresh session by default)
        const drcp = options.usesDrcp;
        const ubyte purity = !drcp ? 0 : options.purity == Purity.self ? 2 : 1;
        call(seq => buildPhase2(login, proxyClient, keys, oracleClientName, options.sessionTimeZone, seq,
                negotiatedFieldVersion, drcp ? options.connectionClass : null, purity));
        sessionValues = readAuthResponse();
        checkServerResponse(sessionValues, keys);

        transport.setTimeouts(options.receiveTimeout, options.sendTimeout);
        // DRCP: the session may be one another connection released, with its end-to-end attributes; the
        // first call sets all five (null ones clear the attribute)
        if (options.usesDrcp)
            resendEndToEnd();
        sessionZone = zoneOf(options.sessionTimeZone);
        databaseZone = UTC();
        databaseZoneKnown = false;
        connectedHost = endpoint;
        state = State.ready;
    }

    /// Reads the answer to an authentication phase: key/value pairs, then the call status.
    private KeyValue[] readAuthResponse() @safe
    {
        KeyValue[] values;
        for (;;)
        {
            const type = reader.u8();
            switch (type)
            {
            case MessageType.parameter:
                values ~= readKeyValues(reader);
                break;
            case MessageType.warning:
                skipWarning(reader);
                break;
            case MessageType.serverSidePiggyback:
                serverPiggyback();
                break;
            case MessageType.error:
                const e = readErrorInfo(reader, serverFieldVersion);
                checkResponseEnd();
                if (e.number != 0)
                    throw new ServerException(e.number, e.message, e.position);
                return values;
            default:
                throw new ProtocolException("Unexpected message type " ~ to!string(type) ~ " in the login response");
            }
        }
    }
}

/// The `std.datetime` zone of a session time zone setting: `+02:00`, `UTC`, `Europe/Lisbon`.
private immutable(TimeZone) zoneOf(string setting) @safe
{
    import core.time : minutes;
    import std.conv : ConvException;
    import std.datetime.timezone : SimpleTimeZone, UTC;
    import dbwire.types.timezone : resolveTimeZone;

    if (setting.length == 6 && (setting[0] == '+' || setting[0] == '-') && setting[3] == ':')
    {
        try
        {
            const m = setting[1 .. 3].to!int * 60 + setting[4 .. 6].to!int;
            if (m == 0)
                return UTC();
            return new immutable SimpleTimeZone(minutes(setting[0] == '-' ? -m : m));
        }
        catch (ConvException)
            return UTC();
    }
    return resolveTimeZone(setting);
}

private ubyte[] randomBytes(size_t n) @safe
{
    import dbwire.crypto.random : secureRandom = randomBytes;

    return secureRandom(n);
}

/// A parsed statement kept with its cursor, to run it again without parsing.
package final class CachedStatement
{
    string sql;
    StatementKind kind;
    Placeholders placeholders;
    uint cursorId; // 0: not parsed
    Parameter[] binds; // the bind metadata it was parsed with
    ColumnInfo[] columns; // a query's columns (a re-execution doesn't send them again)
    immutable(ubyte)[] directions; // PL/SQL: the bind directions (a re-execution gets no IO vector)
    bool inUse; // a query result still reads its rows
    ulong lastUse;
}

/// The host and port of a REDIRECT address (`(ADDRESS=(PROTOCOL=tcp)(HOST=h)(PORT=p))`).
private HostPort redirectEndpoint(string address, HostPort current) @safe
{
    import std.conv : ConvException;
    import oracle.settings : DescriptorNode;

    DescriptorNode node;
    try
        node = DescriptorNode.parse(address);
    catch (ClientException e) // server data: a ProtocolException, so that the next host is tried
        throw new ProtocolException("Invalid REDIRECT address: " ~ e.msg);
    const a = node.key == "ADDRESS" ? node : node.child("ADDRESS");
    if (a is null)
        throw new ProtocolException("Invalid REDIRECT address '" ~ address ~ "'");
    HostPort h;
    h.host = a.value("HOST", current.host);
    try
        h.port = a.value("PORT").length ? a.value("PORT").to!ushort : current.port;
    catch (ConvException)
        throw new ProtocolException("Invalid REDIRECT address '" ~ address ~ "'");
    return h;
}

/// The message for a listener's REFUSE.
private string refuseMessage(int code, string text) @safe pure
{
    string what;
    switch (code)
    {
    case 12_514:
        what = "the listener does not know the requested service";
        break;
    case 12_505:
        what = "the listener does not know the requested SID";
        break;
    case 12_516:
    case 12_519:
    case 12_520:
        what = "no service handler is available";
        break;
    case 12_526:
    case 12_527:
    case 12_528:
        what = "the instance is restricted or blocks new connections";
        break;
    default:
        what = "the listener refused the connection";
        break;
    }
    return code ? "ORA-" ~ zeroPad(code) ~ ": " ~ what ~ " " ~ text : what ~ " " ~ text;
}

private string zeroPad(int code) @safe pure
{
    import std.format : format;

    return format("%05d", code);
}

private string programName() @safe nothrow
{
    try
    {
        import std.file : thisExePath;
        import std.path : baseName;

        return thisExePath().baseName;
    }
    catch (Exception)
        return "oracle-native";
}

private string machineName() @safe nothrow
{
    try
    {
        import std.socket : Socket;

        return Socket.hostName;
    }
    catch (Exception)
        return "localhost";
}

private string userName() @safe nothrow
{
    try
    {
        import std.process : environment;

        version (Windows)
            return environment.get("USERNAME", "unknown");
        else
            return environment.get("USER", environment.get("LOGNAME", "unknown"));
    }
    catch (Exception)
        return "unknown";
}

private uint processId() @safe nothrow
{
    import std.process : thisProcessID;

    return cast(uint) thisProcessID;
}

// --- tests over a scripted transport (oracle.protocol.scripted) ---

version (unittest)
{
    import dbwire.io.mock : MockTransport;
    import dbwire.io.transport : WaitableTransport;
    import oracle.protocol.scripted;

    // A transport over a MockTransport that can refuse writes and run a hook before each read.
    private final class HookTransport : Transport
    {
        import core.time : Duration;

        MockTransport mock;
        bool refuseWrites;
        void delegate() @safe beforeRead;

        this() @safe
        {
            mock = new MockTransport;
        }

        override size_t read(scope ubyte[] b) @safe
        {
            if (beforeRead !is null)
            {
                auto f = beforeRead;
                beforeRead = null;
                f();
            }
            return mock.read(b);
        }

        override void write(scope const(ubyte)[] data) @safe
        {
            if (refuseWrites)
                throw new ConnectionException("write refused");
            mock.write(data);
        }

        override bool dataAvailable() @safe
        {
            return mock.dataAvailable;
        }

        override void close() @safe nothrow
        {
            mock.close();
        }

        override bool connected() const @safe nothrow
        {
            return mock.connected;
        }

        override void setTimeouts(Duration receive, Duration send) @safe
        {
        }
    }

    // The first response of a one-column NUMBER query: its column, `rows` rows, and more to fetch (or not).
    private ubyte[] queryResponse(size_t rows, bool more, uint cursorId = 1) @safe
    {
        TtcWriter w;
        putDescribe(w, [Col(OracleType.number, 22, "N")]);
        foreach (i; 0 .. rows)
            putNumberRow(w, cast(ubyte)(i + 1));
        putError(w, more ? 0 : Connection.noMoreRows, cursorId);
        return dataPacket(w.data);
    }

    private ubyte[] errorResponse(uint number, uint cursorId = 1) @safe
    {
        TtcWriter w;
        putError(w, number, cursorId, "ORA-" ~ to!string(number) ~ ": scripted");
        return dataPacket(w.data);
    }

    /// ORA-00604 over the error `number`: it stopped recursive SQL (#105).
    private ubyte[] recursiveErrorResponse(uint number) @safe
    {
        import std.format : format;

        TtcWriter w;
        putError(w, 604, 1, format("ORA-00604: error occurred at recursive SQL level 1\nORA-%05d: scripted", number));
        return dataPacket(w.data);
    }
}

// query!T: a value that doesn't convert closes the result (a foreach has no handle to close it)
@safe unittest
{
    import std.exception : assertThrown;

    static struct S
    {
        ubyte n;
    }

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    TtcWriter w;
    putDescribe(w, [Col(OracleType.number, 22, "N")]);
    w.u8(MessageType.rowData);
    w.clr([0xC2, 0x04, 0x01]); // 300
    putError(w, 0, 1);
    t.feed(dataPacket(w.data));
    assertThrown!ClientException({
        foreach (s; conn.query!S("SELECT n FROM t"))
        {
        }
    }());
    assert(conn.isOpen && !conn.isBusy);
}

// The pool's idle check (dbwire's IdleCheck): nothing from the server, alive; any data (the server never sends
// unasked), the end of the stream or a failed socket check closes the connection and gives false (#101)
@safe unittest
{
    static final class IdleTransport : Transport
    {
        MockTransport mock;
        bool ended; // dataAvailable reports the end of the stream (the mock has no end)
        bool broken; // dataAvailable throws, as for a failed socket
        bool interrupted; // dataAvailable throws another exception, as vibe.d's InterruptException

        this() @safe
        {
            mock = new MockTransport;
        }

        override size_t read(scope ubyte[] buffer) @safe
        {
            return mock.read(buffer);
        }

        override void write(scope const(ubyte)[] data) @safe
        {
            mock.write(data);
        }

        override bool dataAvailable() @safe
        {
            if (broken)
                throw new ConnectionException("Socket check failed: test");
            if (interrupted)
                throw new Exception("interrupted");
            return ended || mock.dataAvailable;
        }

        override void close() @safe nothrow
        {
            mock.close();
        }

        override bool connected() const @safe nothrow
        {
            return mock.connected;
        }

        override void setTimeouts(Duration receive, Duration send) @safe
        {
        }
    }

    foreach (how; 0 .. 3)
    {
        auto t = new IdleTransport;
        auto conn = Connection.scripted(t);
        t.mock.clearWritten();
        assert(conn.idleConnectionAlive());
        assert(conn.idleConnectionAlive()); // checking consumed nothing
        if (how == 0)
            t.mock.feed(markerPacket(MarkerType.reset));
        t.ended = how == 1;
        t.broken = how == 2;
        assert(!conn.idleConnectionAlive() && !conn.isOpen);
        assert(!conn.idleConnectionAlive()); // closed: still false
        assert(t.mock.written.length == 0, "the check wrote to a dead connection");
    }

    // another exception (an interrupt) closes the socket, without a logoff, and passes
    {
        import std.exception : collectException;

        auto u = new IdleTransport;
        auto c = Connection.scripted(u);
        u.mock.clearWritten();
        u.interrupted = true;
        assert(collectException(c.idleConnectionAlive()) !is null && !c.isOpen && u.mock.written.length == 0);
    }

    // a late cancel: its answer arrives while the connection is idle and is left to the next call
    import core.atomic : atomicStore;

    auto t = new IdleTransport;
    auto conn = Connection.scripted(t);
    atomicStore(conn.cancelPending, true);
    t.mock.feed(markerPacket(MarkerType.reset));
    assert(conn.idleConnectionAlive() && conn.isOpen);
}

// close() with an open transaction rolls it back before the logoff, which would commit it; if the rollback fails,
// it closes the socket without the logoff, and the server rolls back (#74)
@safe unittest
{
    import std.algorithm.searching : canFind;

    foreach (rollbackFails; [false, true])
    {
        auto t = new MockTransport;
        auto conn = Connection.scripted(t);
        TtcWriter w;
        putError(w, 0, 1, null, 1, 0x02); // an INSERT: one row, in a transaction
        t.feed(dataPacket(w.data));
        conn.exec("INSERT INTO t VALUES (1)");
        assert(conn.inTransaction);
        TtcWriter r;
        putError(r, rollbackFails ? 1013 : 0, 0);
        t.feed(dataPacket(r.data)); // the rollback's answer
        TtcWriter l;
        putError(l, 0, 0);
        t.feed(dataPacket(l.data)); // the logoff's answer, if it is sent
        t.clearWritten();
        conn.close();
        const sent = cast(const(ubyte)[]) t.written;
        assert(sent.canFind([cast(ubyte) MessageType.function_, cast(ubyte) FunctionCode.rollback]));
        const logoff = sent.canFind([
            cast(ubyte) MessageType.function_, cast(ubyte) FunctionCode.logoff
        ]);
        assert(logoff == !rollbackFails, rollbackFails ? "logoff after a failed rollback" : "no logoff");
        assert(!conn.isOpen);
    }
}

// A session-fatal error (ORA-00028) closes the connection; other server errors leave it usable (#75)
@safe unittest
{
    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    t.feed(errorResponse(942));
    bool thrown;
    try
        conn.exec("DELETE FROM missing");
    catch (ServerException e)
        thrown = !e.sessionLost;
    assert(thrown && conn.isOpen);
    t.feed(errorResponse(28));
    thrown = false;
    try
        conn.exec("DELETE FROM t");
    catch (ServerException e)
        thrown = e.sessionLost;
    assert(thrown && !conn.isOpen);
    // also under ORA-00604, when the session ended during recursive SQL (#105)
    t = new MockTransport;
    conn = Connection.scripted(t);
    t.feed(recursiveErrorResponse(28));
    thrown = false;
    try
        conn.exec("DELETE FROM t");
    catch (ServerException e)
        thrown = e.sessionLost && e.code == 604 && e.causeCode == 28;
    assert(thrown && !conn.isOpen);
}

// A session-fatal error in a pipeline run one by one (servers before 23ai) ends it too, also with continueOnError
// (#75)
@safe unittest
{
    foreach (continueOnError; [true, false])
    {
        auto t = new MockTransport;
        auto conn = Connection.scripted(t);
        t.feed(errorResponse(28));
        bool thrown;
        try
            conn.pipeline().exec("UPDATE t SET a = 1").exec("UPDATE t SET a = 2").run(continueOnError);
        catch (ServerException e)
            thrown = e.code == 28;
        assert(thrown && !conn.isOpen);
    }
}

// A session-fatal answer in a pipeline (23ai) ends the pipeline: run() throws it (also with continueOnError) and
// the connection is closed (#75)
@safe unittest
{
    foreach (continueOnError; [true, false])
    {
        auto t = new MockTransport;
        auto conn = Connection.scripted(t);
        conn.tns.endOfResponse = true; // pipelining
        assert(conn.supportsPipelining);
        TtcWriter ok;
        putError(ok, 0, 1, null, 1);
        ok.u8(MessageType.endOfResponse);
        t.feed(endOfResponsePacket(ok.data)); // the INSERT: one row
        TtcWriter killed;
        putError(killed, 28, 2, "ORA-00028: your session has been killed");
        killed.u8(MessageType.endOfResponse);
        t.feed(endOfResponsePacket(killed.data)); // then the server closes
        auto p = conn.pipeline().exec("INSERT INTO t VALUES (1)").exec("UPDATE t SET a = 2").exec("DELETE FROM t");
        bool thrown;
        try
            p.run(continueOnError);
        catch (ServerException e)
            thrown = e.code == 28;
        assert(thrown && !conn.isOpen);
    }
}

// A failed fetch in a pipeline (run one by one on servers before 23ai) frees the connection
@safe unittest
{
    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    assert(!conn.supportsPipelining);
    t.feed(queryResponse(1, true));
    t.feed(errorResponse(1476));
    t.feed(queryResponse(1, false, 2));
    auto results = conn.pipeline().query("SELECT 1/(n-2) FROM t").query("SELECT 1 FROM dual").run(true);
    assert(results[0].error !is null && results[0].error.code == 1476);
    assert(results[1].error is null && results[1].result.front.getLong(0) == 1);
    assert(conn.isOpen && !conn.isBusy);

    // and without continueOnError, the error is thrown with the connection free
    t.feed(queryResponse(1, true));
    t.feed(errorResponse(1476));
    bool thrown;
    try
        conn.pipeline().query("SELECT 1/(n-2) FROM t").run();
    catch (ServerException e)
        thrown = e.code == 1476;
    assert(thrown && conn.isOpen && !conn.isBusy);
}

// A cached query that fails when executed again stays cached and usable
@safe unittest
{
    import std.algorithm.searching : canFind;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    enum sql = "SELECT 1/:1 FROM dual";
    t.feed(queryResponse(1, false, 5));
    assert(conn.queryValue!long(sql, 1) == 1);
    assert(conn.statements[sql].cursorId == 5 && !conn.statements[sql].inUse);
    t.feed(errorResponse(1476, 5)); // ORA-01476 on the re-execution
    bool thrown;
    try
        conn.query(sql, 0);
    catch (ServerException e)
        thrown = e.code == 1476;
    assert(thrown && !conn.isBusy && !conn.statements[sql].inUse);
    // the third run re-executes the cached cursor (no SQL text sent), and no cursor is closed
    t.feed(queryResponse(1, false, 5));
    t.clearWritten();
    assert(conn.queryValue!long(sql, 1) == 1);
    assert(!(cast(const(char)[]) t.written).canFind(sql) && conn.cursorsToClose.length == 0);
}

// A response that changes the number of columns after rows is a protocol error (the connection is closed)
@safe unittest
{
    import std.exception : assertThrown;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    TtcWriter w;
    putDescribe(w, [Col(OracleType.number, 22, "A")]);
    putNumberRow(w, 1);
    putDescribe(w, [Col(OracleType.number, 22, "A"), Col(OracleType.number, 22, "B")]);
    putNumberRow(w, 2);
    putError(w, 0, 1);
    t.feed(dataPacket(w.data));
    assertThrown!ProtocolException(conn.query("SELECT a FROM t"));
    assert(!conn.isOpen);
}

// Rows per response are capped (empty columns cost a byte each on the wire, far more in memory)
@safe unittest
{
    import std.exception : assertThrown;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    TtcWriter w;
    putDescribe(w, [Col(OracleType.varchar, 0, "C")]);
    foreach (i; 0 .. conn.maxRowsPerResponse + 1)
        w.u8(MessageType.rowData);
    putError(w, 0, 1);
    t.feed(dataPackets(w.data));
    assertThrown!ProtocolException(conn.query("SELECT NULL FROM t"));
    assert(!conn.isOpen);
}

// exec() of a query whose rows aren't all fetched leaves the connection free
@safe unittest
{
    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    t.feed(queryResponse(1, true));
    conn.exec("SELECT id FROM t FOR UPDATE");
    assert(!conn.isBusy);
}

// commit (and the other calls without a result) mark the connection busy while they wait
@safe unittest
{
    import std.exception : assertThrown;

    auto t = new HookTransport;
    auto conn = Connection.scripted(t);
    TtcWriter w;
    putError(w, 0, 0);
    t.mock.feed(dataPacket(w.data));
    bool busy;
    void whileWaiting() @safe
    {
        busy = conn.isBusy;
        assertThrown!ClientException(conn.exec("SELECT 1 FROM dual")); // another task's call
    }

    t.beforeRead = &whileWaiting;
    conn.commit();
    assert(busy && conn.isOpen && !conn.isBusy);
}

// A cancel whose marker can't be sent leaves nothing pending, and closes the transport (part of the marker may
// be out): the next call fails at once instead of waiting for an ORA-01013
@safe unittest
{
    import std.exception : assertThrown;

    auto t = new HookTransport;
    auto conn = Connection.scripted(t);
    t.mock.feed(queryResponse(1, true));
    auto r = conn.query("SELECT n FROM t");
    r.popFront();
    t.refuseWrites = true;
    conn.cancel();
    t.refuseWrites = false;
    assert(!conn.cancelPending && !t.connected);
    assertThrown!ConnectionException(r.empty);
    assert(!conn.isOpen);
}

// A fiber-mode connection used from another thread is refused before anything changes
@system unittest
{
    import std.exception : assertThrown;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    void nothing()
    {
    }

    conn.owner = new Thread(&nothing); // as if another thread had opened it
    assertThrown!ClientException(conn.exec("COMMIT"));
    assertThrown!ClientException(conn.guarded(() {}));
    conn.cancel(); // does nothing
    assert(conn.isOpen && !conn.isBusy && t.written.length == 0);
}

// guarded: a call while another one waits for its response is refused (the connection stays open);
// an Error inside closes the connection
@system unittest
{
    import std.exception : assertThrown;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    conn.inCall = true;
    assertThrown!ClientException(conn.guarded(() {}));
    assert(conn.isOpen);
    conn.inCall = false;
    assertThrown!Error(conn.guarded(() { throw new Error("scripted"); }));
    assert(!conn.isOpen && !conn.inCall);
}

// A LOB of an earlier lease (a pooled connection returned since) is refused
@safe unittest
{
    import oracle.lob : Lob;
    import oracle.types.typeinfo : CharsetForm;
    import std.exception : assertThrown;

    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    auto lob = new Lob(conn, conn.lease, OracleType.blob, CharsetForm.none, new immutable(ubyte)[40]);
    conn.lease++;
    assertThrown!ClientException(lob.length);
    assert(conn.isOpen && t.written.length == 0);
}

// After a DRCP release the end-to-end attributes all go with the next call
@safe unittest
{
    ConnectionOptions o;
    o.serverType = "pooled";
    auto t = new MockTransport;
    auto conn = Connection.scripted(t, scriptedFieldVersion, o);
    conn.clientIdentifier = "app-user";
    conn.endToEnd.changed = 0; // as if sent
    conn.releaseSession();
    assert(conn.isSessionReleased && conn.endToEnd.changed == 0b11111);
    conn.clearEndToEnd();
    assert(conn.clientIdentifier is null);
}

version (unittest)
{
    // A MARKER packet (4-byte length) of `type`.
    private ubyte[] markerPacket(MarkerType type) @safe pure nothrow
    {
        auto p = new ubyte[11];
        p[3] = 11;
        p[4] = PacketType.marker;
        p[8] = 1;
        p[10] = type;
        return p;
    }

    private enum TimeoutMode
    {
        answers, // the INTERRUPT stops the call: reset, then ORA-01013
        silent, // never answers
        finishedFirst, // the call's complete response, then the reset and ORA-01013
        userCancel, // the user cancels before the call timeout runs out
        interruptFails, // the INTERRUPT can't be written (#88)
        trickles, // answers the INTERRUPT in pieces, a wait apart (#88)
    }

    // A server silent until it gets an INTERRUPT, which it answers as `mode` says; waits return at once
    private final class TimeoutServer : Transport, WaitableTransport, UrgentDataTransport
    {
        import core.time : Duration;

        MockTransport mock;
        TimeoutMode mode;
        int urgentSent; // out-of-band breaks: the urgent bytes sent (#80)
        bool urgentFull; // sendUrgent reports a full send buffer
        bool urgentFails; // sendUrgent throws
        void delegate() @safe userCancel; // TimeoutMode.userCancel: called on the first wait
        const(ubyte)[][] pieces; // TimeoutMode.trickles: the answer, one piece per wait
        bool interruptSeen;
        bool recursive; // answer the INTERRUPT with ORA-00604 over ORA-01013 (#105)
        bool interruptAnswered;
        const(ubyte)[][] laterResponses; // after the INTERRUPT's answer: one per request (data packet) (#106)
        Duration[] ackWaits; // TimeoutMode.trickles: the time each wait after the INTERRUPT was given

        this() @safe
        {
            mock = new MockTransport;
        }

        override size_t read(scope ubyte[] b) @safe
        {
            return mock.read(b);
        }

        override void write(scope const(ubyte)[] data) @safe
        {
            const interrupt = data.length >= 11 && data[4] == PacketType.marker && data[10] == MarkerType.interrupt;
            if (interrupt && mode == TimeoutMode.interruptFails)
            {
                mock.write(data[0 .. 5]); // part of the marker goes out
                throw new ConnectionException("Connection reset by peer");
            }
            mock.write(data);
            if (!interrupt)
            {
                if (interruptAnswered && data.length > 4 && data[4] == PacketType.data && laterResponses.length)
                {
                    mock.feed(laterResponses[0]);
                    laterResponses = laterResponses[1 .. $];
                }
                return;
            }
            final switch (mode)
            {
            case TimeoutMode.answers:
            case TimeoutMode.userCancel:
                mock.feed(markerPacket(MarkerType.reset));
                mock.feed(recursive ? recursiveErrorResponse(1013) : errorResponse(1013));
                interruptAnswered = true;
                break;
            case TimeoutMode.silent:
                break;
            case TimeoutMode.finishedFirst:
                TtcWriter w;
                putError(w, 0, 1, null, 1, 0x02); // an UPDATE: one row, in a transaction
                mock.feed(dataPacket(w.data));
                mock.feed(markerPacket(MarkerType.reset));
                mock.feed(errorResponse(1013));
                break;
            case TimeoutMode.interruptFails:
                break; // (thrown above)
            case TimeoutMode.trickles:
                const answer = markerPacket(MarkerType.reset) ~ errorResponse(1013);
                foreach (i; 0 .. 4)
                    pieces ~= answer[i * answer.length / 4 .. (i + 1) * answer.length / 4];
                interruptSeen = true;
                break;
            }
        }

        override bool dataAvailable() @safe
        {
            return mock.dataAvailable;
        }

        override void close() @safe nothrow
        {
            mock.close();
        }

        override bool connected() const @safe nothrow
        {
            return mock.connected;
        }

        override void setTimeouts(Duration receive, Duration send) @safe
        {
        }

        @property bool canSendUrgent() @safe nothrow
        {
            return true;
        }

        bool sendUrgent(ubyte b) @safe
        {
            if (urgentFails)
                throw new ConnectionException("urgent send failed");
            if (urgentFull)
                return false;
            assert(b == '!');
            urgentSent++;
            return true;
        }

        @property bool canWaitForData() @safe
        {
            return true;
        }

        bool waitForData(Duration timeout) @safe
        {
            import core.time : MonoTime, msecs;

            static void pause() @safe // until the clock moves on (no sleep: blocking calls go through dbwire)
            {
                const start = MonoTime.currTime;
                while (MonoTime.currTime - start < 1.msecs)
                {
                }
            }

            if (interruptSeen)
            {
                ackWaits ~= timeout;
                pause(); // time passes before the next piece
                if (pieces.length)
                {
                    mock.feed(pieces[0]);
                    pieces = pieces[1 .. $];
                }
                return mock.dataAvailable;
            }
            cast(void) timeout; // nothing arrives while waiting
            if (userCancel !is null)
            {
                auto cancel = userCancel;
                userCancel = null;
                cancel(); // answered at once; this wait still runs out
                return false;
            }
            return mock.dataAvailable;
        }
    }
}

// The call timeout cancels the call: ORA-01013 becomes StatementTimeoutException and the connection stays usable;
// a call that ended first keeps its result; a user's cancel stays a plain ORA-01013; no answer closes (#76)
@safe unittest
{
    import core.time : msecs;
    import std.exception : collectException;
    import std.traits : EnumMembers;

    foreach (mode; [EnumMembers!TimeoutMode])
    {
        auto t = new TimeoutServer;
        t.mode = mode;
        ConnectionOptions o;
        o.callTimeout = mode == TimeoutMode.answers ? Duration.zero : 1.msecs;
        auto conn = Connection.scripted(t, scriptedFieldVersion, o);
        if (mode == TimeoutMode.answers) // set on the connection (#84)
        {
            assert(conn.callTimeout == Duration.zero);
            conn.callTimeout = 1.msecs;
        }
        if (mode == TimeoutMode.userCancel)
            t.userCancel = &conn.cancel;
        final switch (mode)
        {
        case TimeoutMode.answers:
            const e = collectException!StatementTimeoutException(conn.exec("UPDATE t SET n = 1"));
            assert(e !is null && e.code == 1013);
            break;
        case TimeoutMode.silent:
            assert(collectException!ConnectionException(conn.exec("UPDATE t SET n = 1")) !is null);
            assert(!conn.isOpen);
            continue;
        case TimeoutMode.finishedFirst:
            assert(conn.exec("UPDATE t SET n = 1") == 1); // the update ran: no timeout
            assert(conn.inTransaction);
            break;
        case TimeoutMode.userCancel:
            const e = collectException!ServerException(conn.exec("UPDATE t SET n = 1"));
            assert(e !is null && e.code == 1013 && cast(const(StatementTimeoutException)) e is null);
            break;
        case TimeoutMode.interruptFails: // the error names the timeout and the cause; the connection is closed (#88)
            const e = collectException!ConnectionException(conn.exec("UPDATE t SET n = 1"));
            assert(e !is null && e.msg == "The call ran into the call timeout (1 ms), and the cancel couldn't be "
                    ~ "sent: Connection reset by peer", e is null ? "no exception" : e.msg);
            assert(e.next !is null && e.next.msg == "Connection reset by peer");
            assert(!conn.isOpen);
            continue;
        case TimeoutMode.trickles: // each wait after data gets the whole 5 seconds again (#88)
            import core.time : seconds;

            const e = collectException!StatementTimeoutException(conn.exec("UPDATE t SET n = 1"));
            assert(e !is null && e.code == 1013);
            assert(t.pieces.length == 0 && t.ackWaits.length >= 2); // the whole answer, over several waits
            foreach (w; t.ackWaits)
                assert(w == 5.seconds, w.toString());
            break;
        }
        assert(conn.isOpen && !conn.isBusy && !conn.cancelPending);
        t.mock.feed(errorResponse(0));
        conn.exec("UPDATE t SET n = 2");
    }
}

// An INTERRUPT that stops recursive SQL gets ORA-00604 over ORA-01013: a timeout still, a user's cancel the server's
// ORA-00604 (#105)
@safe unittest
{
    import core.time : msecs;
    import std.exception : collectException;

    foreach (mode; [TimeoutMode.answers, TimeoutMode.userCancel])
    {
        auto t = new TimeoutServer;
        t.mode = mode;
        t.recursive = true;
        ConnectionOptions o;
        o.callTimeout = 1.msecs;
        auto conn = Connection.scripted(t, scriptedFieldVersion, o);
        if (mode == TimeoutMode.userCancel)
            t.userCancel = &conn.cancel;
        const e = collectException!ServerException(conn.exec("UPDATE t SET n = 1"));
        assert(e !is null && e.causeCode == 1013);
        if (mode == TimeoutMode.answers)
            assert(cast(const(StatementTimeoutException)) e && e.code == 1013, e.msg);
        else
            assert(!cast(const(StatementTimeoutException)) e && e.code == 604, e.msg);
        assert(conn.isOpen && !conn.isBusy && !conn.cancelPending);
        t.mock.feed(errorResponse(0));
        conn.exec("UPDATE t SET n = 2");
    }
}

// A pipeline before 23ai runs its statements as calls, so the call timeout covers each: its error is a
// StatementTimeoutException, also under ORA-00604; with continueOnError it is in the results and the next statement
// runs, without it run() throws it and the next one doesn't run (#106)
@safe unittest
{
    import core.time : msecs;
    import std.exception : collectException;

    foreach (recursive; [false, true])
        foreach (continueOnError; [true, false])
        {
            auto t = new TimeoutServer;
            t.mode = TimeoutMode.answers;
            t.recursive = recursive;
            ConnectionOptions o;
            o.callTimeout = 1.msecs;
            auto conn = Connection.scripted(t, scriptedFieldVersion, o);
            assert(!conn.supportsPipelining);
            t.laterResponses = [errorResponse(0), errorResponse(0)];
            auto p = conn.pipeline().exec("UPDATE t SET n = 1").exec("UPDATE t SET n = 2");
            const(ServerException) e = continueOnError ? p.run(true)[0].error
                : collectException!ServerException(
                        p.run());
            assert(cast(const(StatementTimeoutException)) e, e is null ? "no error" : e.msg);
            assert(e.code == 1013 && e.causeCode == 1013);
            assert(t.laterResponses.length == (continueOnError ? 1 : 2)); // the second statement ran, or not
            assert(conn.isOpen && !conn.isBusy && !conn.cancelPending);
            conn.exec("UPDATE t SET n = 3"); // (the remaining response)
        }
}

// Out-of-band breaks: the call timeout (and cancel()) send an urgent byte, then the INTERRUPT, which gets the one
// answer; a full send buffer: the INTERRUPT alone; a failed urgent send closes, naming the cause; with breaks off,
// no urgent byte (#80)
@safe unittest
{
    import core.atomic : atomicStore;
    import core.time : msecs;
    import std.exception : collectException;

    foreach (variant; ["urgent", "full", "fails", "off"])
    {
        auto t = new TimeoutServer;
        t.mode = TimeoutMode.answers;
        t.urgentFull = variant == "full";
        t.urgentFails = variant == "fails";
        ConnectionOptions o;
        o.callTimeout = 1.msecs;
        auto conn = Connection.scripted(t, scriptedFieldVersion, o);
        atomicStore(conn.tns.oob, variant != "off");
        assert(conn.outOfBandBreaks == (variant != "off"));
        if (variant == "fails")
        {
            const e = collectException!ConnectionException(conn.exec("UPDATE t SET n = 1"));
            assert(e !is null && e.msg == "The call ran into the call timeout (1 ms), and the cancel couldn't be "
                    ~ "sent: urgent send failed", e is null ? "no exception" : e.msg);
            assert(!conn.isOpen);
            continue;
        }
        const e = collectException!StatementTimeoutException(conn.exec("UPDATE t SET n = 1"));
        assert(e !is null && e.code == 1013, variant);
        assert(t.urgentSent == (variant == "urgent" ? 1 : 0), variant);
        assert(conn.isOpen && !conn.isBusy && !conn.cancelPending, variant);
        t.mock.feed(errorResponse(0));
        conn.exec("UPDATE t SET n = 2");
    }
}

// After the ACCEPT: breaks stay in-band when the server declines; on without a check for 18c (version 317); the
// check (an urgent byte, then a RESET marker) when the server asks for it; a full send buffer fails the connect (#80)
@safe unittest
{
    import core.atomic : atomicStore;
    import std.exception : assertThrown;

    Connection fresh(out TimeoutServer t) @safe
    {
        t = new TimeoutServer;
        auto conn = Connection.scripted(t);
        atomicStore(conn.tns.oob, false);
        return conn;
    }

    TimeoutServer t;
    Accept a;
    a.tnsVersion = 319;
    a.options = 0x0001; // DISABLE_OOB=ON
    a.flags2 = AcceptFlags2.checkOob;
    auto conn = fresh(t);
    assert(!conn.enableOob(t, a));
    assert(!conn.outOfBandBreaks && t.urgentSent == 0 && t.mock.written.length == 0);

    a.options = 0x0401;
    a.tnsVersion = 317; // 18c
    a.flags2 = 0;
    conn = fresh(t);
    assert(!conn.enableOob(t, a)); // on, but no check
    assert(conn.outOfBandBreaks && t.urgentSent == 0 && t.mock.written.length == 0);

    a.tnsVersion = 318;
    a.flags2 = AcceptFlags2.checkOob;
    conn = fresh(t);
    assert(conn.enableOob(t, a)); // the check was sent
    assert(conn.outOfBandBreaks && t.urgentSent == 1);
    assert(t.mock.written == markerPacket(MarkerType.reset));

    conn = fresh(t);
    t.urgentFull = true;
    assertThrown!ConnectionException(conn.enableOob(t, a));
}

// A call keeps the call timeout it started with: a change while it runs applies from the next call (#84)
@safe unittest
{
    import core.time : msecs;
    import std.algorithm.searching : canFind;
    import std.exception : collectException;

    auto t = new TimeoutServer;
    t.mode = TimeoutMode.answers;
    auto conn = Connection.scripted(t);
    conn.callTimeout = 1.msecs;
    void change() @safe
    {
        conn.callTimeout = Duration.zero;
    }

    t.userCancel = &change; // called while the call waits
    const e = collectException!StatementTimeoutException(conn.exec("UPDATE t SET n = 1"));
    assert(e !is null && e.msg.canFind("1 ms"));
    assert(conn.callTimeout == Duration.zero && conn.isOpen && !conn.isBusy);
    t.mock.feed(errorResponse(0));
    conn.exec("UPDATE t SET n = 2");
}

// A cancel that reaches the server after the call's response: the response counts, its ORA-01013 is dropped (#76)
@safe unittest
{
    auto t = new HookTransport;
    auto conn = Connection.scripted(t);
    TtcWriter w;
    putError(w, 0, 1, null, 1, 0x02); // an UPDATE: one row, in a transaction
    t.mock.feed(dataPacket(w.data));
    t.mock.feed(markerPacket(MarkerType.reset));
    t.mock.feed(errorResponse(1013));
    t.beforeRead = &conn.cancel; // sent while the response is on its way
    assert(conn.exec("UPDATE t SET n = 1") == 1);
    assert(conn.inTransaction && conn.isOpen && !conn.cancelPending);
    t.mock.feed(errorResponse(0));
    conn.exec("COMMIT");
}

// A user's cancel after a query's first batch: with rows left the query stops (ORA-01013); with all rows read,
// the rows count (#76)
@safe unittest
{
    import std.exception : collectException;

    foreach (more; [true, false])
    {
        auto t = new HookTransport;
        auto conn = Connection.scripted(t);
        t.mock.feed(queryResponse(2, more));
        t.mock.feed(markerPacket(MarkerType.reset));
        t.mock.feed(errorResponse(1013));
        t.beforeRead = &conn.cancel;
        size_t rows;
        const e = collectException!ServerException({
            foreach (row; conn.query("SELECT n FROM t"))
                rows++;
        }());
        if (more)
            assert(e !is null && e.code == 1013 && rows == 0);
        else
            assert(e is null && rows == 2);
        assert(conn.isOpen && !conn.isBusy && !conn.cancelPending);
    }
}

// The call timeout doesn't apply outside `guarded` (the login's calls in `connectTo`) (#76)
@system unittest
{
    import core.time : msecs;

    auto t = new TimeoutServer;
    t.mode = TimeoutMode.silent;
    ConnectionOptions o;
    o.callTimeout = 1.msecs;
    auto conn = Connection.scripted(t, scriptedFieldVersion, o);
    conn.call(seq => buildBareCall(FunctionCode.ping, seq, conn.negotiatedFieldVersion));
    assert(!conn.callRunning);
    conn.awaitResponseData(); // no wait, no INTERRUPT
    assert(!conn.cancelPending && conn.isOpen);
}

// cancel() does nothing while a pipeline's requests are in flight (its answer would be taken for theirs)
@system unittest
{
    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    conn.state = Connection.State.busy;
    conn.tns.inPipeline = true;
    conn.cancel();
    assert(t.written.length == 0 && !conn.cancelPending);
    conn.tns.inPipeline = false;
    conn.cancel();
    assert(t.written.length > 0 && conn.cancelPending);
}

// A fiber-mode connection closed from another thread is only marked closed (the socket is the other thread's)
@system unittest
{
    auto t = new MockTransport;
    auto conn = Connection.scripted(t);
    void nothing()
    {
    }

    conn.owner = new Thread(&nothing);
    conn.close();
    assert(!conn.isOpen && t.written.length == 0 && t.connected);
}

// What @safe code can call (attribute inference of the templates, locked in): struct mapping, single-row insert,
// ubyte[] fields, Variant arguments (lvalues too); a field type with a @system copy keeps a call @system
unittest
{
    import oracle.mapping : ignore;
    import oracle.result : Row;
    import std.variant : Variant;

    static struct Plain
    {
        int id;
        string name;
    }

    static struct WithBytes
    {
        int id;
        ubyte[] data;
    }

    static struct EvilCopy
    {
        int x;
        this(this) @system
        {
        }
    }

    static struct WithEvilCopy
    {
        int id;
        @ignore EvilCopy e;
    }

    static assert(__traits(compiles, (Connection c) @safe { c.insert("t", [Plain(1)]); }));
    static assert(__traits(compiles, (Connection c) @safe { c.insert("t", Plain(1)); }));
    static assert(__traits(compiles, (Connection c) @safe {
            foreach (r; c.query!Plain("q"))
            {
            }
        }));
    static assert(__traits(compiles, (Connection c) @safe { auto r = c.queryRow!Plain("q", 1); }));
    static assert(__traits(compiles, (Connection c) @safe { auto r = c.queryValue!long("q"); }));
    static assert(__traits(compiles, (Connection c) @safe { auto r = c.queryRow!WithBytes("q"); }));
    static assert(__traits(compiles, (Connection c) @safe { c.exec("q", 1, "a"); }));
    static assert(__traits(compiles, (Connection c, ref Variant v) @safe { c.query("q", v); }));
    static assert(__traits(compiles, (Connection c, Row r) @safe { c.exec("q", r.getVariant(0)); }));
    static assert(__traits(compiles, (Pipeline p) @safe { p.query("q", 1); }));
    static Parameter ofIsPure() @safe pure
    {
        return Parameter.of(1);
    }

    static Parameter[2] nullAndOutputArePureNothrow() @safe pure nothrow
    {
        return [Parameter.nullOf!int(), Parameter.output!string()];
    }

    static assert(__traits(compiles, ofIsPure()) && __traits(compiles, nullAndOutputArePureNothrow()));
    static assert(!__traits(compiles, (Connection c) @safe { c.insert("t", WithEvilCopy(1)); }));
}
