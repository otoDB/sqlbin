% SQLBin Manual
<!--
SPDX-FileCopyrightText: Yoran Heling <projects@yorhel.nl>
SPDX-License-Identifier: AGPL-3.0-only
-->

# Setup

Run `sqlbin -c /path/to/config.ini`.

*TODO: Reverse proxy configuration example*

# Configuration Directives

## `[server]`

db
:   URI of the database being queried, formatted as
    `postgresql://user:password@hostname/database`. When connecting to a UNIX
    socket, use the following format:
    `postgresql://user:password@/database?host=/path/to/socket`.

    SQLBin lets users run arbitrary queries over this connection, so it is
    important that the database user does not have more permissions than
    strictly necessary for querying.

storage
:   Path where SQLBin can store data and cached queries.

bind
:   URI for the HTTP server to bind to, supported formats are `tcp://ip:port/`,
    `unix:///path/to/socket` or
    `tls://ip:port?key=private.key&cert=certificate.cert&ca=ca.crt`. While
    HTTPS is technically supported, you'll probably still want to run SQLBin
    behind a reverse proxy anyway.

    Defaults to `tcp://127.0.0.1:8000/`.

gnuplot\_path
:   Path to the `gnuplot-sqlbin` binary for graphing functionality. See the
    *gnuplot/* directory in the SQLBin source repository for instructions on
    how to build this binary.

    While it is technically possible to use an unmodified gnuplot binary, doing
    so is wildly insecure and strongly discouraged. Regular gnuplot allows
    arbitrary shell execution, filesystem access and, for the use case of
    SQLBin, HTML injection, all of which the custom `gnuplot-sqlbin` build
    attempts to protect against.

## `[user]`

SQLBin does not implement its own user management system, but instead expects
that information about the current user is sent through HTTP request headers
from a reverse proxy. Running in single-user mode (with or without a proxy) is
also supported.

A "user" to SQLBin has only two properties: an id and a name. The id is
case-sensitive, used in URLs and stored in the database and should be a stable
identifier to uniquely identify a user. The name is only used for display
purposes and does not have to be unique or stable.

id\_anon
:   User identifier to use when `id_header` not set or the header is not
    present in the request. Default "anonymous".

name\_anon
:   Display name to use when `name_header` is not set or the header is not
    present in the request.

role\_anon
:   User role to assume when `role_header` is not set or the header is not
    present in the request. Only two roles are currently supported:

    editor
    :   Regular user, can run queries and manage their own saved queries.

    admin
    :   Administrator, can view private/unlisted queries and delete/edit
        queries of other users.

    Any other value results in an internal server error.

id\_header
:   Name of the HTTP request header to get the user id from, case-insensitive.

name\_header
:   Name of the HTTP request header to get the display name from,
    case-insensitive.

role\_header
:   Name of the HTTP request header to get the user's role from,
    case-insensitive. See `role_anon` for supported values of this header.

## `[cache]`

SQLBin caches query results in order to provide a snappy user experience. Even
if you'd prefer to always have fresh results from the database, caching queries
for at least a few minutes will ensure that you can navigate the UI without too
many delays.

min\_query\_time
:   Minimum time, in seconds, a query needs to take before it is considered for
    caching. The time is measured until the *first* row is received, which
    means it does not count any processing that the database may do in order to
    send further rows. Defaults to 0.05 (50 ms).

check\_interval
:   Number of seconds between scans through the cache to look for entries older
    than `max_age`. Defaults to 1800 (30 mins).

max\_age
:   Number of seconds after which a cache entry is deleted. Cache entries are
    only checked once every `check_interval`, so it's possible that older
    results are still used. Defaults to 3600 (1 hour).

## `[ui]`

max\_table\_rows
:   Maximum number of query result rows to display in the HTML table. Defaults
    to 10k.

max\_plot\_rows
:   Maximum number of query result rows to pass to gnuplot. Defaults to 10k.

max\_export\_rows
:   Maximum number of query result rows to include in the exports. Defaults to
    100k.

queries\_per\_page
:   Number of entries per page on the query browser. Defaults to 100.

about
:   Path to a HTML file to put on /about.
