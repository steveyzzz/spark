-- Tests for SQL macros: a SQL macro is a SQL scalar function whose body can read columns of the
-- query that calls it. The body names such a column with an optional reference, `name?`, and
-- declares no parameter for it: an optional reference without a qualifier that matches neither a
-- parameter nor a column of a query in the body is a caller reference. A call means what it would
-- mean if the caller had passed each caller reference as an argument.

--SET spark.sql.optionalReferences.enabled=true
--SET spark.sql.macros.enabled=true
--SET spark.sql.path.enabled=true

CREATE TEMPORARY VIEW web_logs AS SELECT * FROM VALUES
  (1, 'Mozilla/5.0', '/index.html', 200),
  (2, 'ELB-HealthChecker/2.0', '/healthz', 200),
  (3, 'curl/8.0', '/ping', 500),
  (4, 'kube-probe/1.29', '/login', 500)
  AS t(id, user_agent, uri, status);
CREATE TEMPORARY VIEW lb_logs AS SELECT * FROM VALUES
  (1, 'Mozilla/5.0'), (2, 'ELB-HealthChecker/2.0') AS t(id, user_agent);
CREATE TEMPORARY VIEW firewall_logs AS SELECT * FROM VALUES
  (1, '10.0.0.1'), (2, '8.8.8.8') AS t(id, src_ip);
CREATE TEMPORARY VIEW waf_logs AS SELECT * FROM VALUES
  (1, 'Mozilla/5.0', '/healthz'), (2, 'Mozilla/5.0', '/home') AS t(id, user_agent, request_path);
CREATE TEMPORARY VIEW api_logs AS SELECT * FROM VALUES
  (1, named_struct('uri', '/ping', 'method', 'GET')),
  (2, named_struct('uri', '/v1/users', 'method', 'GET'))
  AS t(id, http_request);

-- A macro without parameters that reads two columns of the calling query. One definition works
-- for tables that have both columns, one of them, or none: a missing column is NULL.
CREATE TEMPORARY MACRO not_health_check() RETURNS BOOLEAN RETURN
  NOT coalesce(user_agent? RLIKE '(?i)(ELB-HealthChecker|kube-probe)', false)
  AND NOT coalesce(uri? IN ('/healthz', '/ping'), false);

SELECT id FROM web_logs WHERE not_health_check() ORDER BY id;
SELECT id FROM lb_logs WHERE not_health_check() ORDER BY id;
SELECT id FROM firewall_logs WHERE not_health_check() ORDER BY id;
SELECT id, not_health_check() AS keep FROM web_logs ORDER BY id;
FROM web_logs |> WHERE status >= 500 OR not_health_check() |> SELECT id |> ORDER BY id;
-- The result column is named after the call as it is written.
SELECT not_health_check();
SELECT not_health_check(), not_health_check(uri => lower(uri)) FROM web_logs WHERE id = 1;
EXPLAIN EXTENDED SELECT id FROM lb_logs WHERE not_health_check();

-- A call can pass a caller reference by name: a column with another name, a nested field, or
-- NULL to keep the macro from reading a column. The argument is an expression of the calling
-- query, so a name in it must exist unless it is optional itself.
SELECT id FROM waf_logs WHERE not_health_check(uri => request_path) ORDER BY id;
SELECT id FROM api_logs WHERE not_health_check(uri => http_request.uri) ORDER BY id;
SELECT id FROM web_logs WHERE not_health_check(uri => NULL) ORDER BY id;
SELECT id FROM web_logs WHERE not_health_check(URI => lower(uri), user_agent => 'x') ORDER BY id;
SELECT id FROM lb_logs WHERE not_health_check(uri => request_path?) ORDER BY id;
SELECT id FROM lb_logs WHERE not_health_check(uri => request_path) ORDER BY id;
-- A named argument that names neither a parameter nor a caller reference is an error, and so are
-- a caller reference that is passed twice and a positional argument for it.
SELECT id FROM web_logs WHERE not_health_check(urii => uri);
SELECT id FROM web_logs WHERE not_health_check(uri => uri, URI => uri);
SELECT id FROM web_logs WHERE not_health_check(uri);
SELECT id FROM web_logs WHERE not_health_check(uri => uri, 1);

-- A caller reference resolves like an optional reference that the caller writes as an argument.
-- Only a missing name is NULL: an ambiguous name is an error, which an argument by name settles.
SELECT a.id FROM web_logs a JOIN lb_logs b ON a.id = b.id WHERE not_health_check();
SELECT a.id FROM web_logs a JOIN lb_logs b ON a.id = b.id
WHERE not_health_check(user_agent => b.user_agent) ORDER BY a.id;
-- The rules of the clause apply: a column that is not grouped is an error, and a grouped one is
-- not.
SELECT not_health_check(), count(*) FROM web_logs GROUP BY status;
SELECT not_health_check() AS keep, count(*) AS cnt FROM web_logs GROUP BY user_agent, uri
ORDER BY keep, cnt;
SELECT status, count(*) AS cnt FROM web_logs WHERE not_health_check() GROUP BY status;
SELECT status FROM web_logs GROUP BY status HAVING max(not_health_check());
-- A lateral column alias and a column of an outer query are visible to a caller reference.
SELECT '/ping' AS uri, not_health_check() AS keep;
SELECT id, (SELECT not_health_check()) AS keep FROM web_logs ORDER BY id;
SELECT id FROM web_logs w WHERE EXISTS (SELECT 1 FROM lb_logs l WHERE l.id = w.id AND
  not_health_check(uri => w.uri)) ORDER BY id;

-- Parameters work as in a SQL function: they are typed, cast, and can have defaults. A column
-- that the caller must have is a parameter.
CREATE TEMPORARY MACRO is_internal(ip STRING, zone STRING DEFAULT 'internal') RETURNS BOOLEAN
  RETURN ip LIKE '10.%' OR coalesce(network_zone? = zone, false);
SELECT id, is_internal(src_ip) FROM firewall_logs ORDER BY id;
SELECT is_internal('8.8.8.8') AS a, is_internal('8.8.8.8', network_zone => 'internal') AS b,
  is_internal(zone => 'dmz', ip => '8.8.8.8', network_zone => 'dmz') AS c;
SELECT is_internal(src_ip) FROM web_logs;
SELECT is_internal();

-- The body resolves a name first: a parameter, or a column of a query in the body, is not a
-- caller reference, also with `?`.
CREATE TEMPORARY MACRO param_first(uri STRING) RETURN concat(uri?, '!');
SELECT param_first('x') AS r FROM web_logs WHERE id = 1;
CREATE TEMPORARY MACRO body_first() RETURN (SELECT max(id?) FROM VALUES (10), (20) AS s(id));
SELECT id, body_first() AS r FROM web_logs WHERE id = 1;
-- A caller reference in a subquery of the body.
CREATE TEMPORARY MACRO known_uri() RETURN
  EXISTS (SELECT 1 FROM VALUES ('/healthz'), ('/login') AS s(path) WHERE s.path = uri?);
SELECT id, known_uri() AS known FROM web_logs ORDER BY id;
SELECT id, known_uri() AS known FROM lb_logs ORDER BY id;
SELECT id, known_uri(uri => '/login') AS known FROM lb_logs ORDER BY id;

-- A name without `?` never reads the calling query, and a qualifier is a table of the body.
CREATE TEMPORARY MACRO no_marker() RETURN uri IS NULL;
CREATE TEMPORARY MACRO qualified() RETURN web_logs.uri? IS NULL;
CREATE TEMPORARY MACRO nested_field() RETURN http_request?.uri IS NULL;
-- A field of a struct is not optional, so a nested value is passed by name or as a parameter.
CREATE TEMPORARY MACRO method_of() RETURN upper(http_request?.method);
CREATE TEMPORARY MACRO method_of() RETURN upper(method?);
SELECT id, method_of(method => http_request.method) AS m FROM api_logs ORDER BY id;

-- The value of a caller reference has the type that it has in the calling query, and the type of
-- a macro without a RETURNS clause is the type of its body when the caller references are NULL.
CREATE TEMPORARY MACRO type_of_id() RETURN typeof(id?);
SELECT type_of_id() AS a, type_of_id(id => 1.5) AS b FROM web_logs LIMIT 1;
SELECT type_of_id() AS a;
CREATE TEMPORARY MACRO next_id() RETURN id? + 1;
SELECT next_id() AS a, typeof(next_id()) AS b FROM web_logs WHERE id = 1;
DESCRIBE FUNCTION next_id;

-- Macros that call macros: the caller references of the inner macro are caller references of the
-- outer one, and an argument that is passed by name to the outer macro reaches the inner one.
CREATE TEMPORARY MACRO interesting() RETURNS BOOLEAN
  RETURN not_health_check() AND coalesce(status? >= 500, true);
SELECT id FROM web_logs WHERE interesting() ORDER BY id;
SELECT id FROM lb_logs WHERE interesting() ORDER BY id;
SELECT id FROM waf_logs WHERE interesting(uri => request_path) ORDER BY id;
SELECT id FROM web_logs WHERE interesting(status => 500, user_agent => NULL) ORDER BY id;
-- A SQL function is closed: an optional reference of its body does not read the calling query,
-- also when a macro calls the function, and a macro that a temporary function calls reads the
-- body of the function.
CREATE TEMPORARY FUNCTION closed_fn() RETURNS BOOLEAN RETURN uri? IS NULL;
CREATE TEMPORARY MACRO calls_closed_fn() RETURNS BOOLEAN RETURN closed_fn() AND uri? IS NOT NULL;
SELECT id, closed_fn() AS f, calls_closed_fn() AS m FROM web_logs WHERE id = 1;
CREATE TEMPORARY FUNCTION fn_calls_macro(uri STRING) RETURNS BOOLEAN RETURN not_health_check();
SELECT id, fn_calls_macro('/ping') AS a, fn_calls_macro('/home') AS b FROM web_logs WHERE id = 1;

-- A session variable: a caller reference finds it after the columns of the calling query, like a
-- name that the caller writes.
DECLARE VARIABLE threshold INT DEFAULT 100;
CREATE TEMPORARY MACRO is_error() RETURNS BOOLEAN RETURN status? >= coalesce(threshold?, 500);
SELECT id FROM web_logs WHERE is_error() ORDER BY id;
SELECT id FROM (SELECT id, status, 300 AS threshold FROM web_logs) WHERE is_error() ORDER BY id;
DROP TEMPORARY VARIABLE threshold;
SELECT id FROM web_logs WHERE is_error() ORDER BY id;
SELECT id FROM (SELECT id, status, 100 AS threshold FROM web_logs) WHERE is_error() ORDER BY id;

-- A macro cannot be replaced with one that calls it through another macro.
CREATE TEMPORARY MACRO cycle_a() RETURN 1;
CREATE TEMPORARY MACRO cycle_b() RETURN cycle_a() + 1;
CREATE OR REPLACE TEMPORARY MACRO cycle_a() RETURN cycle_b() + 1;
SELECT cycle_b();

-- DESCRIBE shows the names that a macro reads from its caller.
DESCRIBE FUNCTION not_health_check;
DESCRIBE FUNCTION interesting;
DESCRIBE FUNCTION is_internal;
SHOW FUNCTIONS LIKE 'not_health_check';

-- A macro and a function share a namespace, and each has its own DROP and CREATE OR REPLACE.
CREATE TEMPORARY FUNCTION not_health_check() RETURNS BOOLEAN RETURN true;
CREATE OR REPLACE TEMPORARY FUNCTION not_health_check() RETURNS BOOLEAN RETURN true;
CREATE OR REPLACE TEMPORARY MACRO closed_fn() RETURNS BOOLEAN RETURN true;
DROP TEMPORARY FUNCTION not_health_check;
DROP TEMPORARY MACRO closed_fn;
DROP TEMPORARY MACRO IF EXISTS no_such_macro;
DROP TEMPORARY MACRO no_such_macro;
CREATE TEMPORARY MACRO IF NOT EXISTS twice() RETURN 1;
CREATE OR REPLACE MACRO IF NOT EXISTS twice() RETURN 1;
-- The syntax of Hive macros, which has no RETURN, is not supported.
CREATE TEMPORARY MACRO sigmoid (x DOUBLE) 1.0 / (1.0 + exp(-x));

-- Persistent macros. A macro resolves the unqualified names of its body on the SQL path of the
-- query that calls it, so a schema that is earlier on the path overrides a macro that another
-- macro calls.
CREATE TABLE audit_logs USING parquet AS SELECT * FROM VALUES
  (1, named_struct('email', 'alice@example.com')),
  (2, named_struct('email', 'System-User')),
  (3, named_struct('email', 'bot@example.com'))
  AS t(id, user_identity);
CREATE SCHEMA vendor;
CREATE SCHEMA customer;
CREATE MACRO vendor.exclusions() RETURNS BOOLEAN RETURN true;
SET PATH = DEFAULT_PATH, spark_catalog.vendor;
CREATE MACRO vendor.noise_filter() RETURNS BOOLEAN COMMENT 'Drops events of system users.'
  RETURN coalesce(user_email? != 'System-User', true) AND exclusions();
SELECT id FROM audit_logs WHERE noise_filter(user_email => user_identity.email) ORDER BY id;
CREATE MACRO customer.exclusions() RETURNS BOOLEAN
  RETURN coalesce(user_email? NOT LIKE 'bot@%', true);
SET PATH = DEFAULT_PATH, spark_catalog.customer, spark_catalog.vendor;
SELECT id FROM audit_logs WHERE noise_filter(user_email => user_identity.email) ORDER BY id;
SELECT id FROM audit_logs WHERE vendor.noise_filter() ORDER BY id;
SET PATH = DEFAULT_PATH, spark_catalog.vendor;
SELECT id FROM audit_logs WHERE noise_filter(user_email => user_identity.email) ORDER BY id;
DESCRIBE FUNCTION vendor.noise_filter;
SET PATH = DEFAULT_PATH;
SELECT id FROM audit_logs WHERE vendor.noise_filter() ORDER BY id;
SELECT id FROM audit_logs WHERE vendor.noise_filter(user_email => user_identity.email)
ORDER BY id;

-- A cycle between macros can appear after they were created, because a macro binds the functions
-- of its body when it is called.
SET PATH = DEFAULT_PATH, spark_catalog.vendor;
CREATE MACRO vendor.hook() RETURN 1;
CREATE MACRO vendor.calls_hook() RETURN hook() + 1;
CREATE MACRO customer.hook() RETURN vendor.calls_hook() + 1;
SELECT vendor.calls_hook();
SET PATH = DEFAULT_PATH, spark_catalog.customer, spark_catalog.vendor;
SELECT vendor.calls_hook();
SET PATH = DEFAULT_PATH;

-- A persistent view or SQL function resolves with what it stored when it was created, so it
-- cannot call a macro. A temporary view can.
CREATE VIEW audit_view AS SELECT id FROM audit_logs WHERE vendor.exclusions();
CREATE FUNCTION audit_fn() RETURNS BOOLEAN RETURN vendor.exclusions();
CREATE TEMPORARY VIEW audit_temp_view AS
  SELECT id FROM audit_logs WHERE vendor.exclusions() AND coalesce(id? > 1, false);
SELECT * FROM audit_temp_view ORDER BY id;
-- A persistent function that a macro replaces after a view was created with it.
CREATE FUNCTION vendor.keep() RETURNS BOOLEAN RETURN true;
CREATE VIEW keep_view AS SELECT id FROM audit_logs WHERE vendor.keep();
DROP FUNCTION vendor.keep;
CREATE MACRO vendor.keep() RETURNS BOOLEAN RETURN coalesce(id? > 1, true);
SELECT * FROM keep_view;
-- DROP FUNCTION does not drop a macro, and CREATE OR REPLACE FUNCTION does not replace one.
DROP FUNCTION vendor.exclusions;
CREATE OR REPLACE FUNCTION vendor.exclusions() RETURNS BOOLEAN RETURN true;
DROP MACRO vendor.keep;
DROP MACRO IF EXISTS vendor.keep;
DROP MACRO vendor.keep;

-- A statement that modifies rows rejects a macro that reads the calling query, as it rejects
-- optional references: a missing column must not change which rows it modifies.
DELETE FROM audit_logs WHERE id IN (SELECT id FROM web_logs WHERE not_health_check());
UPDATE audit_logs SET id = 0 WHERE id IN (SELECT id FROM web_logs WHERE not_health_check());
INSERT INTO audit_logs SELECT id, named_struct('email', user_agent) FROM web_logs
WHERE id = 1 AND not_health_check();
SELECT count(*) FROM audit_logs;

-- Macros need optional references, and the feature flag.
SET spark.sql.optionalReferences.enabled=false;
SELECT id FROM web_logs WHERE not_health_check() ORDER BY id;
CREATE TEMPORARY MACRO needs_optional_references() RETURN 1;
SET spark.sql.optionalReferences.enabled=true;
SET spark.sql.macros.enabled=false;
SELECT id FROM web_logs WHERE not_health_check() ORDER BY id;
CREATE TEMPORARY MACRO disabled() RETURN 1;
SET spark.sql.macros.enabled=true;

DROP VIEW keep_view;
DROP MACRO customer.hook;
DROP MACRO vendor.calls_hook;
DROP MACRO vendor.hook;
DROP MACRO customer.exclusions;
DROP MACRO vendor.noise_filter;
DROP MACRO vendor.exclusions;
DROP SCHEMA customer;
DROP SCHEMA vendor;
DROP TABLE audit_logs;
