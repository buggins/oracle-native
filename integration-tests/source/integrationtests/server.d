/++
The test server: `ORACLE_HOST` (`host` or `host:port`), `ORACLE_SERVICE`
(default `FREEPDB1`), `ORACLE_USER` (default `testuser`), `ORACLE_PASSWORD`.

TLS tests need a TCPS endpoint: `ORACLE_TLS_HOST` (`host:port`) and
`ORACLE_TLS_CA` (the CA certificate file); they are skipped without them.

The out-of-band break test needs `ORACLE_OOB_HOST` (`host:port`): the same
server reached past Docker's userland port proxy, which drops TCP urgent data
(e.g. the container's IP address), on a server without `DISABLE_OOB=ON` in its
`sqlnet.ora`; it is skipped without it.
+/
module integrationtests.server;

import std.process : environment;
import std.uri : encodeComponent;

import oracle;

/// Whether a server is configured.
bool serverConfigured()
{
    return environment.get("ORACLE_HOST", "").length > 0;
}

/// The service name of the test database.
string serviceName()
{
    return environment.get("ORACLE_SERVICE", "FREEPDB1");
}

/// The test user and password.
string userName()
{
    return environment.get("ORACLE_USER", "testuser");
}

/// ditto
string password()
{
    return environment.get("ORACLE_PASSWORD", "");
}

/// The URL for the test server, with extra `params` (`key=value&...`).
string serverDsn(string params = null)
{
    return dsnFor(environment.get("ORACLE_HOST", ""), params);
}

// The URL for the test database at `host`, with extra `params`
private string dsnFor(string host, string params)
{
    return "oracle://" ~ encodeComponent(userName()) ~ ":" ~ encodeComponent(
            password()) ~ "@" ~ host ~ "/"
        ~ serviceName() ~ (params.length ? "?" ~ params : "");
}

/// The test server past any port proxy, for out-of-band breaks (`ORACLE_OOB_HOST`); empty if not set.
string oobHost()
{
    return environment.get("ORACLE_OOB_HOST", "");
}

/// Connects to the test server at `oobHost`, with extra `params`.
Connection connectToOobHost(string params = null)
{
    return new Connection(ConnectionOptions.fromDsn(dsnFor(oobHost(), params)));
}

/// Options for the test server.
ConnectionOptions serverOptions(string params = null)
{
    return ConnectionOptions.fromDsn(serverDsn(params));
}

/// Connects to the test server.
Connection connectToServer(string params = null)
{
    return new Connection(serverOptions(params));
}

/// The first value of the first row of `sql` as text.
string scalar(Connection conn, string sql)
{
    auto r = conn.query(sql);
    scope (exit)
        r.close();
    if (r.empty)
        return null;
    return r.front.getString(0);
}

/// Drops a table if it exists.
void dropTable(Connection conn, string name)
{
    try
        conn.exec("DROP TABLE " ~ name ~ " PURGE");
    catch (ServerException e)
        if (e.code != 942)
            throw e;
}
