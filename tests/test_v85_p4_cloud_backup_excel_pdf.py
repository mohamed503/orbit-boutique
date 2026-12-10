#!/usr/bin/env python3
"""
Phase 4 (v8.5.0-P4) Comprehensive Verification Suite:
  - AUD-03 (P0): Live PostgreSQL 15 test of migration 058 (idempotency, owner-only RBAC,
                 SHA-256 export/verify, tamper rejection, cross-tenant rejection,
                 Base64 rejection, atomic restore + automatic run_exact_reconciliation_audit).
  - AUD-08 (P1): Real OOXML .xlsx generation (RTL + #,##0.000 LYD + frozen header)
                 verified via Python zipfile/XML + Dry-Run import error reporting.
  - AUD-09 (P1): QR V8-L (>= 150 bytes, 49x49 matrix) + Readex Pro @font-face & anti-clip A4 HTML.
"""
import json
import os
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run_node_json(js_code: str):
    proc = subprocess.run(["node", "-e", js_code], cwd=str(ROOT), capture_output=True, text=True, check=True)
    return json.loads(proc.stdout.strip())


def test_aud08_xlsx_and_dryrun():
    print("[AUD-08] Testing local Zero-CDN OOXML .xlsx export (RTL + 0.000 LYD) & Dry-Run validator...")
    with tempfile.NamedTemporaryFile(suffix=".xlsx", delete=False) as tmp:
        xlsx_path = tmp.name
    try:
        js = f"""
        const fs = require('fs');
        require('./js/xlsx-local-engine.js');
        const E = globalThis.OrbitXlsxEngine;
        const bytes = E.buildXlsxBytes([{{
          name: 'ميزان المراجعة',
          headers: ['الرمز', 'الحساب', 'مدين (د.ل)', 'دائن (د.ل)'],
          rows: [
            ['1110', 'الصندوق الرئيسي', 1250.5, 0],
            ['4100', 'إيرادات المبيعات', 0, 1250.5]
          ],
          moneyCols: [2, 3]
        }}]);
        fs.writeFileSync({json.dumps(xlsx_path)}, Buffer.from(bytes));

        const dry = E.validateImportRows('products', [
          ['name', 'sku', 'price', 'cost_price', 'stock_qty'],
          ['عباية حرير', 'OW-NEW-01', '320.500', '160.000', '12'],
          ['', 'OW-NEW-02', '-5', '-1', '2.5'],
          ['مكرر', 'OW-NEW-01', '100', '50', '3']
        ], {{ variants: [{{ sku: 'OW-EXIST-1' }}] }});

        console.log(JSON.stringify({{
          byteLen: bytes.length,
          totalRows: dry.totalRows,
          validCount: dry.validRows.length,
          errorCount: dry.errorRows.length,
          errRowNums: dry.errorRows.map(e => e.rowNum)
        }}));
        """
        res = run_node_json(js)
        assert res["byteLen"] > 1000, f"Unexpected tiny xlsx: {res}"
        assert res["totalRows"] == 3 and res["validCount"] == 1 and res["errorCount"] == 2, f"Dry-Run mismatch: {res}"
        assert res["errRowNums"] == [3, 4], f"Unexpected error row numbers: {res}"

        with zipfile.ZipFile(xlsx_path, "r") as zf:
            names = set(zf.namelist())
            for req in ["[Content_Types].xml", "xl/workbook.xml", "xl/styles.xml", "xl/worksheets/sheet1.xml"]:
                assert req in names, f"Missing {req} in generated .xlsx"
            sheet_xml = zf.read("xl/worksheets/sheet1.xml").decode("utf-8")
            styles_xml = zf.read("xl/styles.xml").decode("utf-8")
            assert 'rightToLeft="1"' in sheet_xml, "Missing RTL rightToLeft='1' in worksheet XML"
            assert 'state="frozen"' in sheet_xml, "Missing frozen header pane in worksheet XML"
            assert 'formatCode="#,##0.000"' in styles_xml, "Missing 0.000 LYD formatCode in styles.xml"
            ET.fromstring(sheet_xml)
            ET.fromstring(styles_xml)
        print(f"  PASS AUD-08: Valid OOXML .xlsx ({res['byteLen']} bytes, RTL=1, #,##0.000, frozen header) + Dry-Run (1 valid / 2 error rows caught)")
    finally:
        if os.path.exists(xlsx_path):
            os.remove(xlsx_path)


def test_aud09_qr_v8_and_a4_pdf():
    print("[AUD-09] Testing QR V8-L (>= 150 bytes capacity) & Readex Pro A4 print template...")
    js = """
    const Eng = require('./js/orders-returns-engine.js');
    const longUrl = 'https://orbit-boutique-women.pages.dev/?track=ORD-2026-TRIPOLI-99887766&store=orbit-women&verify=sha256-9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b&lang=ar-LY&cur=LYD';
    const grid = Eng.encodeQrMatrixV8L(longUrl);
    const svg = Eng.buildQrSvg(longUrl, { size: 108 });
    const a4 = Eng.buildA4OfficialInvoiceHtml('أوربت بوتيك النسائي', {
      order_number: 'ORD-1001',
      invoice_number: 'INV-1001',
      customer_name: 'سارة المصراتي',
      customer_phone: '0914421199',
      delivery_zone: 'طرابلس',
      subtotal: 390,
      delivery_fee: 15,
      total: 405,
      items: [{ name: 'عباية الكريب الياباني', variant_label: 'أسود / 54', sku: 'OW-ABY-54', qty: 1, unit_price: 390 }]
    }, { storefrontUrl: 'https://orbit-boutique-women.pages.dev', name: 'أوربت بوتيك النسائي' });

    console.log(JSON.stringify({
      urlBytes: Buffer.byteLength(longUrl, 'utf8'),
      qrMaxBytes: Eng.QR_MAX_BYTES,
      matrixSize: grid.length,
      hasSvg: svg.includes('<svg') && svg.includes('viewBox="0 0 53 53"'),
      hasReadexPro: a4.includes("font-family: 'Readex Pro'") && a4.includes('readex-pro-arabic-400.woff2'),
      hasAntiClip: a4.includes('table-header-group') && a4.includes('break-inside: avoid')
    }));
    """
    res = run_node_json(js)
    assert res["urlBytes"] >= 150, f"Test URL too short: {res}"
    assert res["qrMaxBytes"] >= 150, f"QR_MAX_BYTES < 150: {res}"
    assert res["matrixSize"] == 49, f"Expected 49x49 V8-L QR matrix, got {res['matrixSize']}"
    assert res["hasSvg"], "Missing valid 53x53 (49 + quiet 2*2) QR SVG"
    assert res["hasReadexPro"], "Missing embedded Readex Pro @font-face in A4 template"
    assert res["hasAntiClip"], "Missing anti-clip @media print CSS in A4 template"
    print(f"  PASS AUD-09: QR V8-L ({res['matrixSize']}x{res['matrixSize']}, max={res['qrMaxBytes']}B, tested {res['urlBytes']}B URL) + Readex Pro A4 + anti-clip @media print")


def test_aud03_live_pg15_cloud_backup():
    print("[AUD-03] Testing Cloud Backup & Atomic Restore on live PostgreSQL 15...")
    # Reuse the exact PG15 harness from test_contract_drift / psql
    pg_sql = r"""
    DO $$
    DECLARE
      v_owner_a UUID := '11111111-1111-4111-8111-111111111111';
      v_cashier_a UUID := '22222222-2222-4222-8222-222222222222';
      v_owner_b UUID := '33333333-3333-4333-8333-333333333333';
      v_rest_a UUID := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      v_rest_b UUID := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
      v_zone_id UUID := 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
      v_backup JSONB;
      v_tampered JSONB;
      v_b64 JSONB;
      v_res JSONB;
      v_fee NUMERIC;
      v_err TEXT;
      v_exp_logs INT;
      v_res_logs INT;
    BEGIN
      INSERT INTO auth.users (id, email) VALUES
        (v_owner_a, 'owner_a@test.ly'),
        (v_cashier_a, 'cashier_a@test.ly'),
        (v_owner_b, 'owner_b@test.ly')
      ON CONFLICT (id) DO NOTHING;

      INSERT INTO public.restaurants (id, owner_id, name, slug, whatsapp_phone)
      VALUES
        (v_rest_a, v_owner_a, 'Orbit A', 'orbit-a', '218910000001'),
        (v_rest_b, v_owner_b, 'Orbit B', 'orbit-b', '218910000002')
      ON CONFLICT (id) DO NOTHING;

      INSERT INTO public.restaurant_staff (restaurant_id, user_id, role, is_active)
      VALUES
        (v_rest_a, v_owner_a, 'owner', true),
        (v_rest_a, v_cashier_a, 'cashier', true),
        (v_rest_b, v_owner_b, 'owner', true)
      ON CONFLICT DO NOTHING;

      PERFORM public.seed_default_coa(v_rest_a);

      INSERT INTO public.delivery_zones (id, restaurant_id, name, fee, is_active)
      VALUES (v_zone_id, v_rest_a, 'طرابلس المركز', 15.000, true)
      ON CONFLICT (id) DO UPDATE SET fee = 15.000;

      -- 1) Cashier must be blocked from backup export
      PERFORM set_config('request.jwt.claim.sub', v_cashier_a::text, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_cashier_a::text, 'role', 'authenticated')::text, true);
      BEGIN
        PERFORM public.export_restaurant_cloud_backup(v_rest_a);
        RAISE EXCEPTION 'EXPECTED_CASHIER_BLOCK';
      EXCEPTION WHEN OTHERS THEN
        IF position('FORBIDDEN_OWNER_ONLY' IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'Wrong error for cashier export: %', SQLERRM;
        END IF;
      END;

      -- 2) Owner A exports signed SHA-256 cloud backup
      PERFORM set_config('request.jwt.claim.sub', v_owner_a::text, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_a::text, 'role', 'authenticated')::text, true);
      v_backup := public.export_restaurant_cloud_backup(v_rest_a);
      IF (v_backup->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'Export failed'; END IF;
      IF v_backup->>'schema_version' <> '8.5.0' THEN RAISE EXCEPTION 'Bad schema_version'; END IF;
      IF length(v_backup->>'sha256_checksum') <> 64 THEN RAISE EXCEPTION 'Bad sha256 length'; END IF;

      -- 3) Tampered payload must be rejected (SHA-256 mismatch)
      v_tampered := jsonb_set(v_backup, '{data,restaurant,name}', '"Hacked"'::jsonb);
      BEGIN
        PERFORM public.restore_restaurant_cloud_backup(v_rest_a, v_tampered, v_backup->>'sha256_checksum');
        RAISE EXCEPTION 'EXPECTED_CHECKSUM_MISMATCH';
      EXCEPTION WHEN OTHERS THEN
        IF position('BACKUP_CHECKSUM_MISMATCH' IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'Wrong error for tampered backup: %', SQLERRM;
        END IF;
      END;

      -- 4) Cross-tenant restore (Owner B trying to restore Tenant A backup into Tenant B) must fail
      PERFORM set_config('request.jwt.claim.sub', v_owner_b::text, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_b::text, 'role', 'authenticated')::text, true);
      BEGIN
        PERFORM public.restore_restaurant_cloud_backup(v_rest_b, v_backup, v_backup->>'sha256_checksum');
        RAISE EXCEPTION 'EXPECTED_CROSS_TENANT_BLOCK';
      EXCEPTION WHEN OTHERS THEN
        IF position('CROSS_TENANT_BACKUP_FORBIDDEN' IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'Wrong error for cross-tenant restore: %', SQLERRM;
        END IF;
      END;

      -- 5) Base64 image inside backup must be rejected
      PERFORM set_config('request.jwt.claim.sub', v_owner_a::text, true);
      PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_a::text, 'role', 'authenticated')::text, true);
      v_b64 := jsonb_set(v_backup, '{data,restaurant,name}', '"data:image/png;base64,AAAA"'::jsonb);
      BEGIN
        PERFORM public.restore_restaurant_cloud_backup(v_rest_a, v_b64, NULL);
        RAISE EXCEPTION 'EXPECTED_BASE64_BLOCK';
      EXCEPTION WHEN OTHERS THEN
        IF position('BASE64_IMAGE_FORBIDDEN' IN SQLERRM) = 0 THEN
          RAISE EXCEPTION 'Wrong error for base64 restore: %', SQLERRM;
        END IF;
      END;

      -- 6) Modify zone fee, then restore atomically and verify restoration + auto reconciliation (0.000)
      UPDATE public.delivery_zones SET fee = 99.000 WHERE id = v_zone_id;
      v_res := public.restore_restaurant_cloud_backup(v_rest_a, v_backup, v_backup->>'sha256_checksum');
      IF (v_res->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'Restore failed'; END IF;
      IF COALESCE((v_res->'reconciliation'->>'ok')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Post-restore reconciliation audit failed: %', v_res->'reconciliation';
      END IF;

      SELECT fee INTO v_fee FROM public.delivery_zones WHERE id = v_zone_id;
      IF v_fee <> 15.000 THEN
        RAISE EXCEPTION 'Zone fee was not restored! Expected 15.000, got %', v_fee;
      END IF;

      SELECT count(*) INTO v_exp_logs FROM public.audit_logs WHERE restaurant_id = v_rest_a AND action = 'BACKUP_EXPORT';
      SELECT count(*) INTO v_res_logs FROM public.audit_logs WHERE restaurant_id = v_rest_a AND action = 'BACKUP_RESTORE';
      IF v_exp_logs < 1 OR v_res_logs < 1 THEN
        RAISE EXCEPTION 'Missing BACKUP_EXPORT/BACKUP_RESTORE audit logs';
      END IF;
    END $$;
    """

    import shutil
    sys.path.insert(0, str(ROOT / "tests"))
    import test_contract_drift as tcd
    pgdata = Path(tempfile.mkdtemp(prefix="orbit_p4_pg15_"))
    port = 55441
    try:
        psql_base, env, sql_count = tcd.boot_pg15_and_load_schema(pgdata, port)
        mig058 = ROOT / "supabase" / "migrations" / "058_v85_p4_cloud_backup_restore.sql"
        # Idempotency check: re-run 058 a second time
        r1 = subprocess.run(psql_base + ["-v", "ON_ERROR_STOP=1", "-f", str(mig058)], env=env, capture_output=True, text=True)
        assert r1.returncode == 0, f"058 idempotency failed: {r1.stderr}"
        # Execute AUD-03 proof block
        r2 = subprocess.run(psql_base + ["-v", "ON_ERROR_STOP=1"], input=pg_sql, env=env, capture_output=True, text=True)
        assert r2.returncode == 0, f"AUD-03 proof failed: {r2.stderr}"
        print(f"  PASS AUD-03: {sql_count} SQL scripts + 058 idempotency + RBAC + SHA-256 tamper/cross-tenant/Base64 rejection + atomic restore + 0.000 recon PASS!")
    finally:
        subprocess.run(["/usr/lib/postgresql/15/bin/pg_ctl", "-D", str(pgdata), "-m", "immediate", "stop"], capture_output=True)
        shutil.rmtree(pgdata, ignore_errors=True)


if __name__ == "__main__":
    test_aud08_xlsx_and_dryrun()
    test_aud09_qr_v8_and_a4_pdf()
    test_aud03_live_pg15_cloud_backup()
    print("ALL PHASE 4 (v8.5.0-P4) AUD-03 / AUD-08 / AUD-09 TESTS: 100% PASS!")
