# Changelog

All notable changes to oracle-native are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[semantic versioning](https://semver.org/).

## Unreleased

## 0.9.0 — 2026-12-30

dbwire 1.0, with two security fixes, and Easy Connect strings with a user and
password are refused; upgrading is recommended. A minor release because of the
changes to connection strings.

### Changed

- Requires dbwire `~>1.0`. A project that uses several of the connectors, or ddbc, needs releases of all of them
  that accept dbwire 1.0.
- An `@` in the path or a parameter's name of a connection string must be percent-encoded: write
  `oracle://host/a%40b`, not `oracle://host/a@b`. In a parameter's value it still needs no encoding
  (buggins/dbwire#126).

### Fixed

- An Easy Connect string with a user and password, as typed for SQL*Plus (`scott/tiger@db/svc`), is refused. It was
  read as host `scott` and service `tiger@db`, so the client tried to connect to the wrong host, and for some
  passwords the error showed a part of them (#111).
- Errors about a connection string no longer show a password with an unescaped `/` or `?`. A string such as
  `oracle://user:12/34@host/db` is refused; it was read as host `user`, port 12, so the client tried to connect to the
  wrong host (buggins/dbwire#126). `oracle://user:12?x=34@host/db` is still read that way, because an `@` in a
  parameter's value is allowed: percent-encode passwords.
- A secure connection that must verify the server's name is refused when there is no name. With an empty host, set
  in code or sent by a listener's redirect, any certificate of a trusted CA was accepted (buggins/dbwire#127).

## 0.8.0 — 2026-12-05

Errors under ORA-00604 (recursive SQL) and ORA-12801 (parallel query server)
are classified by the error behind them: the call timeout and `sessionLost`
recognise them, and the new `ServerException.causeCode` gives its number
(#105). The docs say how the call timeout and `cancel` cover pipelines (#106).
A minor release: new API (`causeCode`).

### Fixed

- An error that stops recursive SQL arrives as ORA-00604 with the error itself on the next line, e.g.
  `ORA-00604: error occurred at recursive SQL level 1` over `ORA-01013: user requested cancel of current
  operation`. The call timeout and `sessionLost` looked only at the top code: such a timeout came back as a
  plain `ServerException(604)` (ddbc's cancel test hit it, buggins/ddbc#297), and a session killed during
  recursive SQL left the connection open for the pool to hand out again. Both go by the error behind it now
  (#105, PR #107).
- The docs said the call timeout and `cancel` don't cover pipelines. On servers before 23ai they cover each
  statement (run one by one; a timeout is a `StatementTimeoutException`, and with `continueOnError` it is in
  the results and the next statements still run). On 23ai they cover every round trip except the one that
  sends the requests, which only `receive_timeout` bounds (#106, PR #108).

### Added

- `ServerException.causeCode`: the number of the error behind ORA-00604 (recursive SQL) and ORA-12801
  (parallel query server), from the next lines of the message (PL/SQL backtrace lines skipped); `code` for
  other errors (#105, PR #107).

## 0.7.1 — 2026-12-04

The pool drops connections whose session ended while they were idle
(dbwire's `IdleCheck`, #101); dbwire 0.9.13.

### Fixed

- The pool no longer hands out a connection whose session ended while it was idle
  (`ALTER SYSTEM KILL SESSION ... IMMEDIATE`, a restart, a dropped connection), which failed the borrower's
  first call unless it had been idle longer than `pool_ping_after_idle`. `Connection.idleConnectionAlive()`
  implements dbwire's `IdleCheck` (buggins/dbwire#102): the server sends nothing unasked to an idle session,
  so any data or the end of the stream closes the socket (no logoff), and the pool opens another one. The
  check doesn't wait for the server; the answer to a late cancel is left to the next call. A kill without
  `IMMEDIATE` still shows only at the next call (ORA-00028, #75) (#101, PR #102).

### Changed

- Requires dbwire `~>0.9.13`: its vibe.d transport reports the end of the stream to the check
  (buggins/dbwire#120).

## 0.7.0 — 2026-12-04

Opt-in out-of-band breaks, so that, where the server and the network allow, a
cancel or the call timeout stops even a waiting call within milliseconds; and
the corrected documentation of in-band cancels. A minor release: new API.
Requires dbwire 0.9.11.

### Added

- Out-of-band breaks, opt-in (`oob=true`, `ConnectionOptions.oob`; #80):
  `cancel()` and the call timeout send one byte of TCP urgent data before
  the in-band INTERRUPT, so the server stops even a row-lock wait or
  `DBMS_SESSION.SLEEP` within milliseconds instead of at its next poll
  (about 2 or 5 seconds). They work where the server accepts them (not with
  `DISABLE_OOB=ON` in its `sqlnet.ora`) and the connection can send urgent
  data (TCP on POSIX systems: not over TLS, not on Windows);
  `Connection.outOfBandBreaks` tells. Off by default: networks that drop
  urgent data (Docker's port proxy for published ports) make connecting fail
  after `connect_timeout`, with a hint in the error (with no connect
  timeout, it hangs).

### Changed

- The reset handshake sends its RESET under the connection's write lock, on
  every connection: it can't overtake the INTERRUPT of a cancel from another
  thread, which the server would take for a second break, failing the next
  call with ORA-01013 (#80).

### Fixed

- The documentation said that 21c and 23ai don't interrupt a row-lock wait.
  That came from the `gvenzl` container images, which set `DISABLE_OOB=ON`
  and `BREAK_POLL_SKIP=1000`; with the default configuration the server
  notices an in-band cancel within a few seconds there too (checked on 18c,
  21c and 23ai; #80).

## 0.6.2 — 2026-11-27

The wait for the server's answer after a call timeout allows 5 seconds
without data, and the call timeout's cancel, when it can't be sent, names
its cause (#88).

### Fixed

- Call timeout: after the cancel, the connection is closed when 5 seconds
  pass without data, as in postgresql-native and mssql-native. Before, the
  server's answer got 5 seconds in total, so a large response still on its
  way could get a working connection closed (#88).
- Call timeout: when the INTERRUPT can't be sent, the `ConnectionException`
  names the timeout and the cause (also chained as `next`) (#88).

## 0.6.1 — 2026-11-27

The call timeout can be changed on an open connection (#84).

### Added

- `Connection.callTimeout`: the call timeout can be changed on an open
  connection; the new value applies from the next call, and a running call
  keeps the timeout it started with (each fetch of more rows of a
  `QueryResult` is a call of its own). A `ConnectionPool` restores the value of
  `ConnectionOptions` when a connection is returned. For ddbc's
  `Statement.setQueryTimeout` (#84).

## 0.6.0 — 2026-11-26

A call timeout that cancels the call and keeps the connection, and a cancel
that arrives after the call ended no longer hides the call's result (#76);
dbwire 0.9.10. A minor release: new API.

### Added

- `call_timeout` (`ConnectionOptions.callTimeout`, in seconds): how long a
  call (one round trip) may wait for the server, summed over its reads (the
  transfer of a large response counts too); not for the login and pipelines.
  When it runs out, the call is cancelled and the server's ORA-01013 is
  thrown as a `StatementTimeoutException` (a `ServerException`, `code` 1013);
  the connection stays usable, and an open transaction stays open. A call that
  ended before the server saw the cancel keeps its result. The server can't
  interrupt some waits: `DBMS_SESSION.SLEEP`, and a row-lock wait on some
  versions (21c and 23ai; 18c interrupts it; 19c not checked). If it doesn't
  answer within 5 seconds, the connection is closed and the server rolls back
  the open transaction (#76).

### Changed

- Requires dbwire `~>0.9.10` (buggins/dbwire#103), so that over TCPS the
  call timeout sees a response that has already arrived.

### Fixed

- A cancel that reached the server after the call had ended turned the
  call's result into ORA-01013: an UPDATE waiting for a row lock, cancelled,
  then run when the lock was released (and committed with `auto_commit`)
  threw ORA-01013 and lost its row count. The call's complete response is
  returned now, and the ORA-01013 that follows is dropped; only a query with
  rows left to fetch still stops with ORA-01013 (#76).
- `cancel()` called again before the server answered sent a second
  interrupt, whose answer the next call could take for its own; it does
  nothing now while a cancel is pending (#76).

## 0.5.0 — 2026-11-25

Ending a session safely: `close()` rolls back an open transaction instead of
committing it at logoff (#74), and a session-fatal error closes the connection,
so the pool drops it (#75). New `ServerException.sessionLost`; a pipeline now
stops at such an error also with `continueOnError`, hence a minor release.

### Fixed

- `close()` rolls back an open transaction before logging off: the logoff
  committed it, so abandoning a transaction after an error (a deadlock, say)
  by closing the connection committed its earlier statements (#74). If the
  rollback fails, the socket is closed without a logoff.
- A session-fatal error (`ServerException.sessionLost`: ORA-00028 killed,
  ORA-01012 not logged on, ORA-03113 end of file, instance shutdown, ...)
  closes the connection, so the pool no longer hands it out again; every later
  call failed (#75). In a pipeline such an error ends the pipeline, also with
  `continueOnError`, and `run()` throws it.

### Added

- `ServerException.sessionLost`: whether the error means the session is gone.

## 0.4.3 — 2026-11-23

`io` and `io_mode` given together (keys in any case): the modes are compared,
not the text, with dbwire's shared check; dbwire 0.9.9.

### Fixed

- `io` and `io_mode` given together: the modes are compared, not the text, so
  `io=auto&io_mode=auto_` is accepted, and an invalid value is reported as such
  (`io=fibers&io_mode=phobos`: "Invalid value 'fibers' for 'io'"), not as a
  conflict. Two spellings of one key (`io=vibe&IO=phobos`) are a conflict too;
  before, one of them was ignored. The check is dbwire's `checkIoModeKeys`
  (buggins/dbwire#95), shared by all connectors (#69). Requires dbwire 0.9.9.

## 0.4.2 — 2026-11-18

The time zone region table from Oracle 23.26.4 (`America/Coyhaique` no longer
throws); the I/O mode option is also accepted as `io`, and `io_mode=auto`
works; dbwire 0.9.8.

### Added

- The I/O mode option `io_mode` can also be given as `io` for short, as in all
  connectors (buggins/dbwire#83, #61). Giving both with different values is an
  error. Requires dbwire 0.9.8.

### Changed

- The data-type negotiation also lists type 667, which Oracle 23.26.4 accepts
  unchanged; the list is now generated by `tools/identitytypes.d` (#65).

### Fixed

- `io_mode=auto` is accepted; only `auto_` worked before (buggins/dbwire#83, #61).
- `TIMESTAMP WITH TIME ZONE` values in the region `America/Coyhaique` no
  longer throw "Unknown time zone region ID 419": the region table is
  regenerated from Oracle 23.26.4 (time zone file version 46, 601 regions;
  #63).

## 0.4.1 — 2026-11-12

A `PooledConnection` collected by the garbage collector no longer crashes;
dbwire 0.9.6.

### Fixed

- A `PooledConnection` finalized by the GC (a field of an object nobody
  references) no longer rolls back and releases its session from the
  finalizer, which could crash (`InvalidMemoryOperationError`, or a segfault
  when the pool was finalized first, at exit). It now touches neither the
  pool nor the connection, which stays checked out: call `release` before
  dropping an object that holds one (#57). Needs dbwire 0.9.6 (dbwire#79).

## 0.4.0 — 2026-11-10

The fixes and improvements from a code review: robustness, security and
thread safety (#45), float text (#46), attributes, D idioms and dip1000
(#47), performance (#48), PBKDF2 iteration counts (#42); and dbwire 0.9
(#43, #53).

### Changed

- `numberToDouble` (and `Value.getDouble`/`Row.getDouble`) is no longer
  `pure`: values beyond its exact fast path are read with C's `strtod` (#48).

From the review of attributes and D idioms (#47):

- `@safe` code can pass a `Variant` (e.g. `row.getVariant(0)`) to `exec`,
  `query`, `queryRow`, `queryValue`, `Parameter.of` and pipelines: arguments
  are taken by `auto ref` (a `Variant` copy is `@system`). `insert(table,
  row)` with one struct is `@safe` too (it sliced a pointer).
- `readValue!(ubyte[])` (and `ubyte[]` fields of `query!T`/`queryRow!T`)
  returns a copy: it cast the row's immutable bytes to mutable, which made
  those calls `@system`. `immutable(ubyte)[]` and `const(ubyte)[]` fields
  share the bytes as before.
- `makeVariant` is no longer public (it is `package(oracle)`, constrained to
  types without elaborate copies or destructors): a public `@trusted`
  template that copies a `T` hid `@system` postblits.
- Fewer `@trusted` blocks (dbwire's `fromBigEndian`/`toBigEndian` for the
  BINARY_FLOAT/DOUBLE bits, file functions that are `@safe` in Phobos,
  values built as `string`/`immutable` instead of cast), more `pure` and
  `nothrow` (request builders, `Value`/`Row` getters, `QueryResult.close`),
  enum names parsed without `std.conv`, specific exception types caught.
  CI runs the unit tests with `-preview=dip1000` on the latest compilers.

### Performance

From the review of allocations (#48; numbers in `doc/benchmarks.md`, from
the new `bench/` subpackage with an in-memory server):

- Rows: DATA packets are read straight from the socket into the reader's
  buffer (no copy per packet), values are carved from a shared arena (4 to
  64 KB buffers; a value kept alive keeps its buffer alive), and the rows'
  value arrays come from one array per fetch: iterating rows 2.7 times
  faster, 252 bytes per row instead of 456 for 8 columns.
- Long values in chunks (LONG, LOBs read as LONG, JSON and VECTOR images)
  are read into one growing array instead of one per chunk.
- NUMBER getters without text: `getLong`, `getDouble` (exact for up to 15
  digits and powers of ten up to ±22, else C's `strtod`, correctly rounded:
  Phobos's parser was used before and isn't always), `getDecimal` and
  `getString` (one allocation): 3 to 13 times faster.
- DATE, TIMESTAMP, time zone and interval texts (also in JSON text) built
  in a stack buffer instead of `format`: about 10 times faster.
- `insert`: the parameters of each round trip in one reused array, and
  positional binds in placeholder order taken over without rearranging them
  (also `execMany`): 2.4 times faster.
- Requests: written by index into a growing buffer, sent without being
  copied into a second one, through one reused packet buffer.
- `queryRow` and `queryValue` fetch one row with the execution instead of
  `fetchSize` rows.
- `Variant` parameters: the type is found by identity (5 times faster);
  VECTOR images encoded into one array (4.5 times faster) and decoded from
  one slice (3 times faster); OSON text appends unescaped runs as slices;
  JSON strings without escapes are slices of the text; `?` placeholders are
  rewritten without temporary strings.
- BINARY_FLOAT and BINARY_DOUBLE text (`getString`, `getDecimal`, JSON text
  and JSON binds) from dbwire's `shortestDigits` instead of a loop of
  `snprintf` and `strtod` calls (#46): 4 to 6 times faster, one allocation
  (doubles like prices: 1.1 µs and 184 B per value before, 0.26 µs and 16 B
  now). The text is the same as before (compared over 2.3 million values);
  values below about 1e-20 or above 1e35 take dbwire's `BigInt` path and are
  slower (about 9 µs; buggins/dbwire#65). dbwire `~>0.9.1` (which has
  `shortestDigits`).

### Fixed

- Float text and JSON binds no longer depend on the C locale (#46): after
  `setlocale(LC_NUMERIC, "de_DE.UTF-8")` (GTK and Qt applications do that)
  `getString` gave `1,5e-07`, `getDecimal` failed, and a JSON bind
  `{"a":1.5}` was stored as `{"a":1}`. VECTOR text likewise.

From the code review (#45):

- A failed fetch in a pipeline (the second batch of rows hitting ORA-01476,
  for example) left the connection busy for good; it is now that operation's
  error (with `continueOnError` the later operations still run).
- A cached query that failed when it ran again (a data error on its second
  execution) stayed "in use" in the statement cache: it was parsed again on
  every later run and its cursor never closed.
- `query!T`: a value that didn't convert (NUMBER 300 into a `ubyte` field)
  left the connection busy; the result is closed now.
- `exec` of a query whose rows weren't all in the first response left the
  connection busy.
- `commit`, `rollback`, `ping` and `releaseSession` didn't mark the
  connection busy while waiting for their answer, so another task could start
  a call on it; a call while another one waits (a LOB read included) is now
  refused.
- `cancel()`: a marker that couldn't be sent left a cancel pending, so the
  next call waited for an ORA-01013 that never came (the connection is closed
  now: part of the marker may be out); a cancel racing with the end of a call
  could interrupt the next one, a pipeline included. During a pipeline, and for a
  fiber-mode connection called from another thread, `cancel()` does nothing.
- A fiber-mode connection used from another thread is refused before anything
  changes (it used to close the connection from that thread); `close()` from
  another thread only marks it closed.
- A query whose LOB define failed returned a result instead of the error.
- The TLS options (wallet) are read once before connecting, and a socket whose
  TLS handshake failed is closed.
- `ConnectionPool`: a returned connection is rolled back right away (its
  locks were held while it was idle) and its end-to-end attributes are
  cleared (the next borrower inherited `CLIENT_IDENTIFIER`, `MODULE`,
  `ACTION`); LOBs of an earlier borrower are refused.
- DRCP: the end-to-end attributes are sent again with the call that attaches
  a session (a session switch lost them), and a new connection clears those a
  released session kept from its previous user.
- `Vector.toString` read out of bounds (a crash in release builds) for NaN or
  infinite elements; they print as `Nan`, `Inf`, `-Inf`.
- Server data that could crash or exhaust the client: deeply nested REDIRECT
  addresses and JSON text (`getJson`), OSON images whose containers share
  children (exponential expansion), a response changing a result's number of
  columns, unbounded metadata lengths (now 1 MiB), rows per response, LOB
  data and listener RESEND packets.
- PBKDF2 iteration counts from the server must be 1 to 1,000,000 (#42): 0
  failed, and a huge count kept the client busy for hours. A malformed
  authentication response is a `ProtocolException` (failover goes on).
- Error messages about a connection string no longer show the password of
  its `user:password@` part (passwords in query parameters: buggins/dbwire#65), and
  `ConnectionOptions.toString` hides `password`, `walletPassword` and
  `tls.keyPassword`.
- `getJson` turns out-of-range numbers into a `ClientException`;
  `getDuration` refuses intervals beyond what a `Duration` holds (about 10.7
  million days) instead of overflowing.
- `tnsnames.ora`: an `IFILE` cycle through a relative path (`../`) is found
  (it recursed until the path was too long).

### Changed

- `ssl_server_dn_match=off` (`tls.skipNameCheck`) without `SSL_SERVER_CERT_DN`
  needs a wallet or `tls.caFile`: with the system's CAs, a certificate any
  public CA issued for any domain passed (#45).
- `Connection.clearEndToEnd()` clears the end-to-end attributes.

- dbwire 0.9 (`~>0.9.0`, #43), like clickhoused and postgresql-native:
  the fixes from its code review (huge TZif counts rejected before
  allocating, the next address tried when a socket can't be created, a
  `ClientException` instead of an `assert` for 0 PBKDF2 iterations, faster
  character set conversions, fewer allocations).
- `connect_timeout=0` (`ConnectionOptions.connectTimeout = Duration.zero`)
  means no time limit. With dbwire 0.8 connecting failed at once.
- dbwire `~>0.9.3` (#53): a `?password=` or `wallet_password=` in a connection
  string is masked in error messages; a tiny positive timeout no longer
  means "no limit"; large values announced by the server (CLOB/BLOB chunks)
  are read as the data arrives instead of being allocated up front; faster
  decoding of AL16UTF16 text; float text 4 to 5 times faster outside about
  1e-20…1e35, without allocating. The float text layout (`formatDigits`) and
  the date/interval text buffer (`TextBuffer`) now come from dbwire (the
  same text).

## 0.3.1 — 2026-11-07

### Changed

- dbwire 0.8 (`~>0.8.0`, #38), the same as postgresql-native 0.5 and
  clickhoused 0.9, so they can be used in one build (and in ddbc). With it,
  `TIMESTAMP WITH TIME ZONE` values with a region name follow the tz
  database's TZif files (buggins/dbwire#33): the local mean time before a
  zone's first transition and daylight saving time after 2037.

## 0.3.0 — 2026-11-03

### Added

- Proxy authentication (#21): `ConnectionOptions.proxyClient` (parameter
  `proxy_client`), or the user name written `proxy[target]`: the proxy user
  logs in with its own password to a session of the target user, who must
  allow it (`ALTER USER target GRANT CONNECT THROUGH proxy`).
- `tnsnames.ora` connect aliases (#22): `ConnectionOptions.parse` (and so
  `new Connection(alias, user, password)` and pools) resolves a name such as
  `SALES` through `tnsnames.ora` in `config_dir` (new option `configDir`),
  `$TNS_ADMIN` or `$ORACLE_HOME/network/admin`, with several names per
  entry, comments and `IFILE` includes; parameters may follow the alias
  (`SALES?config_dir=/etc/oracle`).
- Wallets and server certificate subjects (#22): `walletLocation`
  (`wallet_location`, `MY_WALLET_DIRECTORY` in descriptors) reads an Oracle
  wallet in PEM form (`ewallet.pem`): its certificates are the trusted CAs,
  and its private key (password `walletPassword` / `wallet_password`) and
  certificate are used for mutual TLS. `serverCertDn` (`ssl_server_cert_dn`,
  `SSL_SERVER_CERT_DN`) checks the server certificate's subject instead of
  the host name; `ssl_server_dn_match=off` / `SSL_SERVER_DN_MATCH=off` checks
  only the certificate chain. Needs dbwire 0.6.
- Pipelines (#20): `conn.pipeline().exec(...).query(...).commit().run()`
  sends the statements together and reads their responses afterwards on 23ai
  (one round trip; `Connection.supportsPipelining`), and runs them one by
  one on older servers, with the same `PipelineResult`s (row counts, OUT
  values, all rows of queries, errors with `run(true)`). The client now
  offers TNS 319 and uses END_OF_RESPONSE when the server offers it.
- DRCP, Database Resident Connection Pooling (#23): `serverType` `pooled`
  (`:pooled`, `server=pooled`, `(SERVER=POOLED)`) with a connection class
  (`connectionClass`, `pool_connection_class`, `POOL_CONNECTION_CLASS`) and
  purity (`purity`, `pool_purity`, `POOL_PURITY`). A `ConnectionPool` hands
  the session back to the database's pool when a connection is returned
  (`Connection.releaseSession`), with a connection class of its own and
  purity `self`; closing a DRCP connection ends its session without a logoff.
- JSON parameters (#24): `std.json.JSONValue` values and JSON text
  (`Parameter.json`) are sent as JSON, encoded by the client in Oracle's
  binary format (OSON), so the server doesn't parse text: for JSON columns,
  PL/SQL `JSON` parameters (IN, OUT, IN OUT) and `RETURNING ... INTO`
  (`Parameter.output!JSONValue`). Numbers in JSON text are kept exactly
  (rounded to NUMBER's precision, or BINARY_DOUBLE outside its range, as the
  server's parser does); field names longer than 255 bytes need 23ai. Servers
  before 21c get the text. `Variant` parameters take `JSONValue` too.
- `INTERVAL YEAR TO MONTH` values inside JSON are decoded (`P1Y2M`).

### Fixed

- The session-return server piggyback was read with the wrong layout (it
  comes with DRCP). `Connection.sessionId` and `serialNumber` follow the
  session the server attaches.
- A statement parsed again while its SQL was cached and in use (an open
  result of the same SQL) kept its cursor open on the server after its result
  was done; it is closed now.
- Running a PL/SQL block with OUT parameters a second time on a connection
  (a re-execution of its cached cursor) failed with ORA-03146 and the server
  closed the connection: the client sent values for the OUT parameters and
  didn't know their directions without the server's IO vector.
- `BINARY_FLOAT` and `BINARY_DOUBLE` values inside JSON read as
  `JSON_SERIALIZE` writes them (`0.00001`, `100`, `1E+300`), not as
  `1e-05`, `1e+02`, `1e+300`.

## 0.2.0 — 2026-11-03

### Added

- Newer types and the 23.4 protocol (#7): the client now speaks TTC field
  version 24 (23.4; 21c negotiates 16, 18c 11). `JSON` columns (21c) are
  decoded from Oracle's binary JSON (OSON) to their text, as
  `JSON_SERIALIZE` writes it, and `Value.getJson` gives a `std.json` value.
  `VECTOR` columns (23ai) read as `Vector` (FLOAT32, FLOAT64, INT8, BINARY,
  sparse; `getVector`, text as `FROM_VECTOR` writes it), and `Vector`,
  `float[]` and `double[]` parameters are sent as VECTOR. `BOOLEAN` columns
  arrive natively, and `bool` parameters are sent as `BOOLEAN` to 23ai
  (`NUMBER` 1/0 to older servers), also for PL/SQL `BOOLEAN` parameters.
- Column metadata of 23ai: SQL domain, annotations, VECTOR dimensions and
  format; `isJson` / `isOson` flags (`ColumnInfo`).
- End-to-end attributes: `Connection.moduleName`, `action`,
  `clientIdentifier`, `clientInfo`, `dbOp`, sent with the next call.

### Fixed

- Queries with a `JSON` column failed with ORA-01002.

## 0.1.0 — 2026-11-03

First release.

### Added

- High-level API (#6): `ConnectionPool` / `PooledConnection` for threads and
  vibe.d fibers (dbwire's pool core; `pool_*` connection string parameters;
  uncommitted changes rolled back when a connection is handed out again),
  struct mapping (`query!T`, `queryRow!T`, `queryValue!T`, `insert` with
  array DML; `@column`, `@ignore`), fiber-mode tests against vibe-core 1.x
  and 2.x, examples (`:example-basic`, `:example-vibe`).
- LOBs and long data (#5): CLOB, NCLOB and BLOB columns fetched with their
  contents (as LONG / LONG RAW) or, with the `lob_locators` option, as
  locators; `Lob` (length, read and readText at offsets, write and
  writeText, trim, free), `Value.getLob`, `getLobSize`; temporary LOBs
  (`Connection.createLob`) bound as parameters; BFILE reads; strings and
  bytes of any length bound (values over 32767 bytes are sent after the
  others, as LONG binds require).
- Bind variables and statements (#4): `:1`, `:name` and `?` placeholders,
  `Parameter` (D values to Oracle types, NULLs, named binds, `Variant`),
  OUT and IN OUT parameters (`Parameter.output`, `inOut`, `refCursor`),
  `RETURNING ... INTO` (one value per changed row), `QueryResult.outputs`,
  `rowCount` and `implicitResults`, REF cursors; array DML (`execMany`) with
  row counts per row and batch errors; a statement cache per connection
  (re-execution with new values, re-parse when a table changed; option
  `statement_cache_size`); `Connection.cancel`.
- Data types (#3): `BINARY_FLOAT`/`BINARY_DOUBLE`, `DATE`, `TIMESTAMP` (with
  nanoseconds), `WITH TIME ZONE` (offsets and regions, with a region table
  generated from the server by `tools/tzregions.d`), `WITH LOCAL TIME ZONE`
  (converted from the database to the session time zone), `INTERVAL YEAR TO
  MONTH`, `INTERVAL DAY TO SECOND`, `LONG`, `LONG RAW`, `UROWID`; `NUMBER` as an
  exact `Decimal`. New `Value` type and getters (`getInt`, `getBool`,
  `getDecimal`, `getDate`, `getTime`, `getDateTime`, `getSysTime`,
  `getNanoseconds`, `getDuration`, `getMonthInterval`, `getVariant`); the
  texts of dates, timestamps and intervals are those of the server.
- Connecting and first statements (#2):
  - the listener handshake (TNS 318: CONNECT, ACCEPT, REFUSE, REDIRECT,
    RESEND, SDU up to 2 MB), protocol and data-type negotiation, Native Network
    Encryption declined (servers requiring it are refused with a clear error);
  - O5LOGON password logins with 11g and 12c verifiers, the server's proof
    checked, session information (`serverVersion`, `sessionId`,
    `serialNumber`, `serviceName`, `databaseName`, `maxIdentifierLength`);
  - TLS (TCPS) through dbwire with certificate and host name verification;
  - `oracle://` URLs, Easy Connect (`[tcps://]host[:port]/service[:server][/instance]`)
    and connect descriptors (address lists, `LOAD_BALANCE`, `SID`,
    `INSTANCE_NAME`, `SERVER`); failover to the next address; client
    identification and session time zone options;
  - `exec` (row counts), `query` (rows fetched in batches, duplicate-column
    compression), `commit`, `rollback`, `ping`, `close` (logoff), an
    `autoCommit` option, server errors with ORA code and position, cursors
    closed with the next call;
  - `NUMBER` (text, `long`, `double`), `VARCHAR2`/`CHAR`/`NVARCHAR2`/`NCHAR`
    text, `RAW` (hex), `ROWID`;
  - integration tests on 23ai, 21c and 18c in thread and fiber mode, TLS
    through a test proxy.
- Repository scaffold (#1): dub package `oracle-native` (module `oracle`) on
  dbwire 0.5, CI on Linux, Windows and macOS with DMD and LDC down to frontend
  2.097, Oracle Database Free 23ai and XE 21c service containers for
  integration tests, lint and documentation checks.
