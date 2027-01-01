-- Runs once, when the data directory is created. Nextcloud gets a plain role
-- that owns its database: given a superuser, its installer creates a second
-- account whose password exists only in config.php, which breaks restores.
\getenv app_user APP_USER
\getenv app_password APP_PASSWORD
\getenv app_db APP_DB
CREATE ROLE :"app_user" LOGIN PASSWORD :'app_password';
CREATE DATABASE :"app_db" OWNER :"app_user";
-- The superuser is then only reachable from inside the pod, over the socket.
ALTER ROLE postgres PASSWORD NULL;
