-- Huella: por tabla, filas y md5 de todas ellas; secuencias, índices, restricciones, extensiones y roles.
SET timezone = 'UTC';
SELECT 'tabla ' || table_name || ' ' || (xpath('/row/h/text()', query_to_xml(format(
    'select count(*) || %L || coalesce(md5(string_agg(f::text, %L order by f::text)), %L) as h from public.%I f',
    ' filas md5=', ',', '-', table_name), false, true, '')))[1]::text
FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY table_name COLLATE "C";
SELECT 'secuencia ' || sequencename || ' ' || coalesce(last_value::text, '-') FROM pg_sequences WHERE schemaname = 'public' ORDER BY sequencename COLLATE "C";
SELECT 'indice ' || indexdef FROM pg_indexes WHERE schemaname = 'public' ORDER BY indexname COLLATE "C";
-- Al restaurar, PostgreSQL reescribe los CHECK con listas (los mismos valores con las conversiones de
-- tipo en otro lugar): se comparan sin conversiones, paréntesis ni espacios.
SELECT 'restriccion ' || conrelid::regclass || ' ' || conname || ' '
    || regexp_replace(pg_get_constraintdef(oid), '::(character varying|text)(\[\])?|[() ]', '', 'g')
FROM pg_constraint WHERE connamespace = 'public'::regnamespace ORDER BY conrelid::regclass::text COLLATE "C", conname COLLATE "C";
SELECT 'extension ' || extname FROM pg_extension ORDER BY extname COLLATE "C";
-- Roles propios (los de Patroni y el superusuario los crea el clúster nuevo), sus atributos y pertenencias.
SELECT 'rol ' || rolname || ' ' || concat_ws(',', rolsuper, rolcreatedb, rolcreaterole, rolcanlogin, rolreplication)
FROM pg_roles WHERE rolname !~ '^pg_' AND rolname NOT IN ('clickclak', 'postgres', 'replicador', 'rebobinador') ORDER BY rolname COLLATE "C";
SELECT 'miembro ' || m.rolname || ' de ' || g.rolname FROM pg_auth_members a JOIN pg_roles g ON g.oid = a.roleid JOIN pg_roles m ON m.oid = a.member
WHERE m.rolname NOT IN ('clickclak', 'postgres', 'replicador', 'rebobinador') AND m.rolname !~ '^pg_' ORDER BY (m.rolname || g.rolname) COLLATE "C";
SELECT 'permiso_base ' || rolname || ' conectar=' || has_database_privilege(rolname, current_database(), 'CONNECT')
FROM pg_roles WHERE rolname !~ '^pg_' AND rolname NOT IN ('clickclak', 'postgres', 'replicador', 'rebobinador') ORDER BY rolname COLLATE "C";
