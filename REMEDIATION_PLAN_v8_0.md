# Orbit Boutique Women — v8.0.0 IFRS / IAS 2 & Dynamic Payments Master Remediation Plan

- **Baseline Tag:** `v7.8.0-pre-v8-accounting`
- **Target Release:** `v8.0.0-accounting-erp-release`
- **Accounting Framework:** IFRS / IAS 2 (Perpetual Inventory + Moving Weighted Average) / IAS 16 (PPE)
- **Functional Currency & Precision:** LYD (`NUMERIC(15,3)` — 3 decimal places, `0.000` reconciliation tolerance)
- **Execution Mode:** Strict STOP-Gated, Single-Phase-Per-Conversation, Append-Only Migrations (`040`–`044`)

---

## Approved Financial Policy Overlay (Locked in Phase 1)

1. **Delivery Fees (Flexible Mode):** Supports 3 explicit modes per zone/order:
   - `store_revenue` → `CR 4200` Delivery Revenue
   - `third_party_courier` → `CR 2140` Courier Payable (liability settled against courier COD)
   - `store_absorbed` → `DR 5210` Shipping/Packaging Expense (free delivery borne by store)
2. **Sales Tax / VAT:** Currently exempt (`0%` Libya retail), schema stays tax-ready (`tax_rate DEFAULT 0`, `tax_amount DEFAULT 0`, GL `2160` ready for future manual activation).
3. **Cash Drawer vs. Main Treasury:** Dedicated `1111` Cash Drawer (`POS_DRAWER`) receives POS cash sales and sweeps net cash to `1110` Main Treasury (`MAIN_CASH`) on shift close (`Z-Report`) via `treasury_transfers`.
4. **Payment Method Fees & Clearing Accounts:** Optional per payment method (`use_clearing_account`, `clearing_account_id` e.g. `1129`, `fee_percent`, `fee_min`, `fee_max`). Gateway fees post to `DR 5250 Bank & Payment Gateway Fees` without reducing gross sales revenue.

---

## Anti-Hallucination & Zero-Regression Rules

1. **Never modify migrations `001`–`039`.** All DB changes live in `040`–`044` and MUST be 100% idempotent.
2. **Mandatory Zero-Regression Gate before every Commit/Tag:**
   - `bash tests/audit_static_and_syntax.sh` (5/5 PASS)
   - `python3 tests/test_contract_drift.py` (0 drifts)
   - `bash tests/test_pg15_full_erp.sh` (100% PASS)
   - `bash tests/test_v77_p0_regression.sh` & `test_v77_p1_regression.sh` (100% PASS)
   - `bash tests/test_v78_p4_ui_and_csp.sh` (7/7 PASS)
   - New phase numerical proof script (`tests/test_v80_pX_*.sh`) proving Trial Balance diff = `0.000`.
3. **Update `PROGRESS.json` and `HANDOFF.md`** before creating the phase STOP-Gate tag and packaging the ZIP.

---

## Phase Roadmap (`P0` – `P6`)

| Phase | Branch | STOP-Gate Tag | Primary Deliverables |
| :--- | :--- | :--- | :--- |
| **P0** | `feat/v8.0.0-accounting-erp` | `v8.0.0-P0-baseline` | `REMEDIATION_PLAN_v8_0.md`, `PROGRESS.json` init, baseline green proof |
| **P1** | `feat/v8.0-p1-treasuries` | `v8.0.0-P1-treasuries` | `040_v80_p1_treasuries_and_payment_methods.sql`, `tests/test_v80_p1_treasuries.sh` |
| **P2** | `feat/v8.0-p2-purchases-ias2` | `v8.0.0-P2-purchases-ias2` | `041_v80_p2_landed_costs_and_supplier_advances.sql`, `tests/test_v80_p2_purchases_ias2.sh` |
| **P3** | `feat/v8.0-p3-pos-shifts` | `v8.0.0-P3-pos-shifts` | `042_v80_p3_pos_split_delivery_ar_shifts.sql`, `tests/test_v80_p3_pos_shifts.sh` |
| **P4** | `feat/v8.0-p4-ppe-equity-returns` | `v8.0.0-P4-ppe-equity-returns` | `043_v80_p4_returns_nrv_ppe_expenses_equity.sql`, `tests/test_v80_p4_ppe_equity_returns.sh` |
| **P5** | `feat/v8.0-p5-reconciliation` | `v8.0.0-P5-reconciliation` | `044_v80_p5_exact_reconciliation_000.sql`, `tests/test_v80_p5_reconciliation_000.sh`, updated `test_pg15_full_erp.sh` |
| **P6** | `feat/v8.0-p6-dynamic-ui` | `v8.0.0-accounting-erp-release` | Zero-Hardcoding UI (`admin-app.js`, `admin-erp-ops.js`, `admin-reports.js`, `supabase-client.js`, `admin.html`), `tests/test_v80_p6_ui_and_contract.sh` |
