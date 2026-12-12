#!/usr/bin/env python3
"""
Orbit Boutique Women ERP — Automated Frontend-to-PostgreSQL Contract Drift CI
Verifies every rpc(...) parameter, auth role privilege, and anon/staff select(...)
column across js/*.js directly against live PostgreSQL 15 pg_proc & information_schema.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT_DIR = Path(__file__).resolve().parent.parent
PG_BIN = Path(os.environ.get("PG_BIN", "/usr/lib/postgresql/15/bin"))


def run_cmd(cmd, env=None, input_text=None):
    res = subprocess.run(
        cmd,
        env=env,
        input=input_text,
        text=True,
        capture_output=True,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"Command failed ({res.returncode}): {' '.join(map(str, cmd))}\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res.stdout


def strip_js_comments(src: str) -> str:
    # Remove /* ... */ and // ... comments while preserving strings
    out = []
    i, n = 0, len(src)
    in_str = None
    while i < n:
        ch = src[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(src[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
        else:
            if ch in ("'", '"', "`"):
                in_str = ch
                out.append(ch)
                i += 1
            elif ch == "/" and i + 1 < n and src[i + 1] == "/":
                while i < n and src[i] != "\n":
                    i += 1
            elif ch == "/" and i + 1 < n and src[i + 1] == "*":
                i += 2
                while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                    i += 1
                i += 2
            else:
                out.append(ch)
                i += 1
    return "".join(out)


def find_matching_delim(src: str, start: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    in_str = None
    i, n = start, len(src)
    while i < n:
        ch = src[i]
        if in_str:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            in_str = ch
        elif ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def split_top_level_args(arg_str: str) -> list:
    args = []
    cur = []
    depth_p = depth_b = depth_k = 0
    in_str = None
    i, n = 0, len(arg_str)
    while i < n:
        ch = arg_str[i]
        if in_str:
            cur.append(ch)
            if ch == "\\" and i + 1 < n:
                cur.append(arg_str[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            in_str = ch
            cur.append(ch)
        elif ch == "(":
            depth_p += 1
            cur.append(ch)
        elif ch == ")":
            depth_p -= 1
            cur.append(ch)
        elif ch == "{":
            depth_b += 1
            cur.append(ch)
        elif ch == "}":
            depth_b -= 1
            cur.append(ch)
        elif ch == "[":
            depth_k += 1
            cur.append(ch)
        elif ch == "]":
            depth_k -= 1
            cur.append(ch)
        elif ch == "," and depth_p == 0 and depth_b == 0 and depth_k == 0:
            args.append("".join(cur).strip())
            cur = []
        else:
            cur.append(ch)
        i += 1
    if cur:
        tail = "".join(cur).strip()
        if tail:
            args.append(tail)
    return args


def extract_top_level_obj_keys(obj_expr: str) -> list:
    s = obj_expr.strip()
    if not (s.startswith("{") and s.endswith("}")):
        return []
    inner = s[1:-1]
    parts = split_top_level_args(inner)
    keys = []
    for part in parts:
        part = part.strip()
        if not part or part.startswith("..."):
            continue
        m = re.match(r"^(?:['\"]([A-Za-z0-9_]+)['\"]|([A-Za-z_][A-Za-z0-9_]*))\s*:", part)
        if m:
            keys.append(m.group(1) or m.group(2))
        else:
            # ES6 shorthand property e.g. { p_period_id }
            m2 = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)$", part)
            if m2:
                keys.append(m2.group(1))
    return keys


def extract_auth_mode(opts_expr: str) -> str:
    if not opts_expr:
        return "auto"
    m = re.search(r"\bauth\s*:\s*['\"](anon|staff|user|auto)['\"]", opts_expr)
    return m.group(1) if m else "auto"


def parse_select_columns(expr: str, constants: dict) -> list:
    expr = expr.strip()
    raw_select = None

    if expr.startswith("{") and expr.endswith("}"):
        # Look for select: '...' or select: CONSTANT
        m_str = re.search(r"\bselect\s*:\s*['\"]([^'\"]+)['\"]", expr)
        m_var = re.search(r"\bselect\s*:\s*([A-Z_][A-Z0-9_]*)\b", expr)
        if m_str:
            raw_select = m_str.group(1)
        elif m_var and m_var.group(1) in constants:
            raw_select = constants[m_var.group(1)]
    else:
        # Query string like `restaurant_id=eq.${...}&select=id,name&limit=100`
        m_qs = re.search(r"\bselect=([A-Za-z0-9_.,()!*:\-]+)", expr)
        if m_qs:
            raw_select = m_qs.group(1)

    if not raw_select:
        return []

    # Strip embedded relation sub-selects like order_items(id,qty)
    cols = []
    buf = []
    depth = 0
    for ch in raw_select:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            token = "".join(buf).strip()
            buf = []
            if token:
                cols.append(token)
        else:
            if depth == 0:
                buf.append(ch)
    if buf:
        token = "".join(buf).strip()
        if token:
            cols.append(token)

    clean_cols = []
    for col in cols:
        if col == "*" or "!" in col or "(" in col:
            continue
        # Handle PostgREST alias syntax alias:column_name
        if ":" in col:
            col = col.split(":", 1)[1].strip()
        # Strip type casts if any
        col = col.split("::", 1)[0].strip()
        if re.match(r"^[a-z_][a-z0-9_]*$", col):
            clean_cols.append(col)
    return clean_cols


def scan_js_contracts() -> tuple:
    rpc_calls = []
    select_calls = []
    constants = {}

    for js_file in sorted((ROOT_DIR / "js").glob("*.js")):
        raw = js_file.read_text(encoding="utf-8")
        src = strip_js_comments(raw)

        # Capture string-array constants like PUBLIC_VARIANT_COLUMNS = [...].join(',')
        for m in re.finditer(r"const\s+([A-Z_][A-Z0-9_]*)\s*=\s*\[(.*?)\]\.join\(\s*['\"],['\"]\s*\)", src, re.S):
            items = re.findall(r"['\"]([a-z_][a-z0-9_]*)['\"]", m.group(2))
            if items:
                constants[m.group(1)] = ",".join(items)

        # Scan rpc('fn_name', ...)
        for m in re.finditer(r"(?<![A-Za-z0-9_$.])rpc\s*\(", src):
            paren_start = m.end() - 1
            paren_end = find_matching_delim(src, paren_start, "(", ")")
            if paren_end == -1:
                continue
            args = split_top_level_args(src[paren_start + 1 : paren_end])
            if not args:
                continue
            m_fn = re.match(r"^['\"]([a-z_][a-z0-9_]*)['\"]$", args[0])
            if not m_fn:
                continue
            fn_name = m_fn.group(1)
            payload_expr = args[1] if len(args) > 1 else "{}"
            opts_expr = args[2] if len(args) > 2 else ""

            # If payload is a local variable like `rpc('fn', body, ...)`, resolve nearest `const body = { ... }`
            param_keys = extract_top_level_obj_keys(payload_expr)
            if not param_keys and re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", payload_expr):
                var_name = payload_expr
                window_before = src[max(0, m.start() - 1500) : m.start()]
                matches = list(re.finditer(rf"\b(?:const|let|var)\s+{re.escape(var_name)}\s*=\s*\{{", window_before))
                if matches:
                    obj_start = matches[-1].end() - 1
                    obj_end = find_matching_delim(window_before, obj_start, "{", "}")
                    if obj_end != -1:
                        param_keys = extract_top_level_obj_keys(window_before[obj_start : obj_end + 1])

            rpc_calls.append({
                "file": str(js_file.relative_to(ROOT_DIR)),
                "fn": fn_name,
                "params": param_keys,
                "auth": extract_auth_mode(opts_expr),
            })

        # Scan select('table', ...)
        for m in re.finditer(r"(?<![A-Za-z0-9_$.])select\s*\(", src):
            paren_start = m.end() - 1
            paren_end = find_matching_delim(src, paren_start, "(", ")")
            if paren_end == -1:
                continue
            args = split_top_level_args(src[paren_start + 1 : paren_end])
            if len(args) < 2:
                continue
            m_tbl = re.match(r"^['\"]([a-z_][a-z0-9_]*)['\"]$", args[0])
            if not m_tbl:
                continue
            table_name = m_tbl.group(1)
            cols = parse_select_columns(args[1], constants)
            opts_expr = args[2] if len(args) > 2 else ""
            select_calls.append({
                "file": str(js_file.relative_to(ROOT_DIR)),
                "table": table_name,
                "columns": cols,
                "auth": extract_auth_mode(opts_expr),
            })

    return rpc_calls, select_calls, constants


def boot_pg15_and_load_schema(pgdata: Path, port: int):
    env = os.environ.copy()
    env["PGTZ"] = "Africa/Tripoli"
    run_cmd([str(PG_BIN / "initdb"), "-D", str(pgdata), "-U", "postgres", "--auth=trust", "--encoding=UTF8", "--locale=C.UTF-8"], env=env)
    run_cmd([
        str(PG_BIN / "pg_ctl"), "-D", str(pgdata),
        "-l", str(pgdata / "pg.log"),
        "-o", f"-k /tmp -p {port} -c listen_addresses=''",
        "start",
    ], env=env)

    psql = [str(PG_BIN / "psql"), "-h", "/tmp", "-p", str(port), "-U", "postgres", "-v", "ON_ERROR_STOP=1", "-q"]
    run_cmd(psql + ["-c", "CREATE DATABASE orbit_contract_ci;"], env=env)

    bootstrap_sql = """
    CREATE SCHEMA IF NOT EXISTS auth;
    DO $$ BEGIN
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN CREATE ROLE anon NOLOGIN; END IF;
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
    END $$;
    CREATE TABLE IF NOT EXISTS auth.users (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), email TEXT UNIQUE);
    CREATE OR REPLACE FUNCTION auth.uid() RETURNS UUID LANGUAGE sql STABLE AS $$
      SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID;
    $$;
    GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
    -- Match Supabase default schema privileges (RLS + explicit column REVOKEs enforce access control)
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO anon, authenticated, service_role;
    ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO anon, authenticated, service_role;
    GRANT USAGE ON SCHEMA auth TO authenticated, service_role;
    CREATE SCHEMA IF NOT EXISTS storage;
    CREATE TABLE IF NOT EXISTS storage.buckets (id TEXT PRIMARY KEY, name TEXT NOT NULL, public BOOLEAN DEFAULT false, file_size_limit BIGINT, allowed_mime_types TEXT[]);
    CREATE TABLE IF NOT EXISTS storage.objects (id UUID PRIMARY KEY DEFAULT gen_random_uuid(), bucket_id TEXT NOT NULL REFERENCES storage.buckets(id), name TEXT NOT NULL, owner UUID, metadata JSONB DEFAULT '{}'::jsonb);
    CREATE OR REPLACE FUNCTION storage.foldername(name TEXT) RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
      SELECT (string_to_array(name, '/'))[1:GREATEST(array_length(string_to_array(name, '/'), 1) - 1, 0)];
    $$;
    GRANT USAGE ON SCHEMA storage TO anon, authenticated, service_role;
    GRANT SELECT ON storage.buckets TO anon, authenticated, service_role;
    GRANT SELECT, INSERT, UPDATE, DELETE ON storage.objects TO anon, authenticated, service_role;
    """
    run_cmd(psql + ["-d", "orbit_contract_ci"], env=env, input_text=bootstrap_sql)

    progress = json.loads((ROOT_DIR / "PROGRESS.json").read_text(encoding="utf-8"))
    sql_files = progress["sql_migration_order"]
    for rel in sql_files:
        path = ROOT_DIR / rel
        if not path.exists():
            raise FileNotFoundError(f"Migration listed in PROGRESS.json not found: {rel}")
        run_cmd(psql + ["-d", "orbit_contract_ci", "-f", str(path)], env=env)

    return psql + ["-d", "orbit_contract_ci", "-At", "-F", "\t"], env, len(sql_files)


def fetch_db_metadata(psql_base, env):
    # 1. Functions in public schema from pg_proc
    fn_query = """
    SELECT
      p.proname,
      p.oid::regprocedure::text,
      COALESCE(array_to_json(p.proargnames)::text, '[]'),
      p.pronargs,
      p.pronargdefaults,
      has_function_privilege('anon', p.oid, 'EXECUTE'),
      has_function_privilege('authenticated', p.oid, 'EXECUTE')
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.prokind = 'f';
    """
    fn_rows = run_cmd(psql_base + ["-c", fn_query], env=env).strip().splitlines()
    db_funcs = {}
    for line in fn_rows:
        if not line.strip():
            continue
        proname, sig, argnames_json, nargs, ndefaults, anon_ok, auth_ok = line.split("\t")
        argnames = json.loads(argnames_json)
        nargs = int(nargs)
        ndefaults = int(ndefaults)
        req_count = max(0, nargs - ndefaults)
        required_args = [a for a in argnames[:req_count] if a]
        db_funcs.setdefault(proname, []).append({
            "signature": sig,
            "argnames": [a for a in argnames if a],
            "required": required_args,
            "anon_exec": anon_ok == "t",
            "auth_exec": auth_ok == "t",
        })

    # 2. Tables & columns + anon/authenticated SELECT column privileges
    col_query = """
    SELECT
      c.table_name,
      c.column_name,
      has_column_privilege('anon', format('public.%I', c.table_name), c.column_name, 'SELECT'),
      has_column_privilege('authenticated', format('public.%I', c.table_name), c.column_name, 'SELECT')
    FROM information_schema.columns c
    WHERE c.table_schema = 'public';
    """
    col_rows = run_cmd(psql_base + ["-c", col_query], env=env).strip().splitlines()
    db_cols = {}
    for line in col_rows:
        if not line.strip():
            continue
        tbl, col, anon_sel, auth_sel = line.split("\t")
        db_cols.setdefault(tbl, {})[col] = {
            "anon_select": anon_sel == "t",
            "auth_select": auth_sel == "t",
        }

    return db_funcs, db_cols


def main():
    rpc_calls, select_calls, constants = scan_js_contracts()
    print(f"Scanned JS contracts: {len(rpc_calls)} rpc(...) calls, {len(select_calls)} select(...) calls")

    pgdata = Path(tempfile.mkdtemp(prefix="pg_contract_ci_"))
    port = 55439
    errors = []

    try:
        psql_base, env, sql_count = boot_pg15_and_load_schema(pgdata, port)
        print(f"Loaded {sql_count} SQL migrations cleanly into PostgreSQL 15 (Africa/Tripoli)")
        db_funcs, db_cols = fetch_db_metadata(psql_base, env)

        # Verify every RPC call
        for call in rpc_calls:
            fn = call["fn"]
            overloads = db_funcs.get(fn)
            if not overloads:
                errors.append(f"[RPC MISSING] {call['file']}: rpc('{fn}') not found in public.pg_proc")
                continue

            js_params = set(call["params"])
            matched = None
            for ov in overloads:
                ov_args = set(ov["argnames"])
                ov_req = set(ov["required"])
                if js_params.issubset(ov_args) and ov_req.issubset(js_params):
                    matched = ov
                    break

            if not matched:
                # Report exact diff against first overload
                ov0 = overloads[0]
                unknown = sorted(js_params - set(ov0["argnames"]))
                missing = sorted(set(ov0["required"]) - js_params)
                errors.append(
                    f"[RPC DRIFT] {call['file']}: rpc('{fn}') params mismatch against {ov0['signature']} "
                    f"(unknown={unknown}, missing_required={missing})"
                )
                continue

            if call["auth"] == "anon" and not matched["anon_exec"]:
                errors.append(f"[RPC PRIV DRIFT] {call['file']}: rpc('{fn}', auth='anon') lacks anon EXECUTE privilege")
            if call["auth"] in ("staff", "user") and not matched["auth_exec"]:
                errors.append(f"[RPC PRIV DRIFT] {call['file']}: rpc('{fn}', auth='{call['auth']}') lacks authenticated EXECUTE privilege")

        # Verify every SELECT call & column privileges
        anon_checked = 0
        staff_checked = 0
        for call in select_calls:
            tbl = call["table"]
            if tbl not in db_cols:
                errors.append(f"[TABLE MISSING] {call['file']}: select('{tbl}') table not found in information_schema")
                continue

            for col in call["columns"]:
                if col not in db_cols[tbl]:
                    errors.append(f"[COLUMN MISSING] {call['file']}: select('{tbl}') references nonexistent column '{col}'")
                    continue
                if call["auth"] == "anon":
                    anon_checked += 1
                    if not db_cols[tbl][col]["anon_select"]:
                        errors.append(
                            f"[ANON COLUMN DENIED] {call['file']}: select('{tbl}') with auth='anon' "
                            f"requests denied column '{col}' (P0-1 regression!)"
                        )
                elif call["auth"] in ("staff", "user"):
                    staff_checked += 1
                    if not db_cols[tbl][col]["auth_select"]:
                        errors.append(
                            f"[AUTH COLUMN DENIED] {call['file']}: select('{tbl}') with auth='{call['auth']}' "
                            f"requests denied column '{col}'"
                        )

        # Also explicitly verify PUBLIC_VARIANT_COLUMNS against anon SELECT
        if "PUBLIC_VARIANT_COLUMNS" in constants:
            for col in constants["PUBLIC_VARIANT_COLUMNS"].split(","):
                col = col.strip()
                if not col:
                    continue
                if col not in db_cols.get("product_variants", {}) or not db_cols["product_variants"][col]["anon_select"]:
                    errors.append(f"[PUBLIC_VARIANT_COLUMNS DRIFT] anon cannot SELECT product_variants.{col}")

        if errors:
            print("\nCONTRACT DRIFT DETECTED:")
            for e in errors:
                print("  FAIL:", e)
            sys.exit(1)

        print(
            f"PASS: 0 contract drifts detected! "
            f"({len(rpc_calls)}/{len(rpc_calls)} RPC signatures & privileges, "
            f"{len(select_calls)}/{len(select_calls)} table selects, "
            f"{anon_checked} anon columns & {staff_checked} staff columns verified against live PG 15)"
        )
    finally:
        if pgdata.exists():
            subprocess.run([str(PG_BIN / "pg_ctl"), "-D", str(pgdata), "-m", "immediate", "stop"], capture_output=True)
            shutil.rmtree(pgdata, ignore_errors=True)


if __name__ == "__main__":
    main()
