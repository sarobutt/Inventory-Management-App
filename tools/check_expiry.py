"""Checks which products have no expiry date (and no batch code) in the database.

Run in VS Code's terminal (same key as the product export, found in Downloads automatically):
    python3 tools/check_expiry.py                 overall counts, per company and storage unit
    python3 tools/check_expiry.py PO-0012          also checks every item of that order

It also saves  missing_expiry_<date>.xlsx  listing every product without an expiry date,
so they can be filled in. It only READS the database (about 1 read per product).
"""
import datetime as dt
import sys
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from export_products import find_keys  # noqa: E402


def code_key(raw) -> str:
    """Barcode compare key: leading zeros / Excel formats don't matter (same as the app)."""
    s = str(raw or "").strip().replace(" ", "")
    if s.endswith(".0") and s[:-2].isdigit():
        s = s[:-2]
    return (s.lstrip("0") or "0") if s.isdigit() else s.lower()


def main() -> int:
    try:
        import firebase_admin
        from firebase_admin import credentials, firestore
        from openpyxl import Workbook
        from openpyxl.styles import Font
    except ImportError:
        print("Missing packages. Run:  pip3 install firebase-admin openpyxl")
        return 1

    keys = sorted(find_keys(), key=lambda f: f.stat().st_mtime, reverse=True)
    if not keys:
        print("No Firebase key found in Downloads, Desktop or Documents (see tools/export_products.py).")
        return 1
    firebase_admin.initialize_app(credentials.Certificate(str(keys[0])))
    db = firestore.client()
    order_no = sys.argv[1].strip() if len(sys.argv) > 1 else ""

    companies = {c.id: (c.to_dict() or {}).get("name", "") for c in db.collection("companies").stream()}
    stores = {s.id: (s.to_dict() or {}).get("name", "") for s in db.collection("stores").stream()}
    products = {p.id: (p.to_dict() or {}) for p in db.collection("products").stream()}

    def has_expiry(d):
        return d.get("expiryDate") is not None

    total = len(products)
    with_exp = sum(1 for d in products.values() if has_expiry(d))
    with_batch = sum(1 for d in products.values() if (d.get("batchCode") or "").strip())
    print(f"\nProducts: {total}")
    print(f"  with an expiry date : {with_exp}")
    print(f"  WITHOUT expiry date : {total - with_exp}")
    print(f"  with a batch code   : {with_batch}")

    # Per company / storage unit
    per = defaultdict(lambda: [0, 0])
    for d in products.values():
        k = (companies.get(d.get("companyId", ""), "?"), stores.get(d.get("storeId", ""), "?"))
        per[k][0] += 1
        per[k][1] += 0 if has_expiry(d) else 1
    print("\nMissing expiry dates by company / storage unit (only where some are missing):")
    for (company, store), (n, missing) in sorted(per.items()):
        if missing:
            print(f"  {company:30.30} {store:22.22} {missing:5} of {n}")

    # Same barcode elsewhere with an expiry date?
    by_code = defaultdict(list)
    for pid, d in products.items():
        if (d.get("sku") or "").strip():
            by_code[code_key(d.get("sku"))].append(pid)
    fixable = sum(
        1 for pid, d in products.items()
        if not has_expiry(d) and (d.get("sku") or "").strip()
        and any(has_expiry(products[o]) for o in by_code[code_key(d.get("sku"))] if o != pid)
    )
    print(f"\nWithout expiry but the same barcode has one in another storage unit: {fixable}")
    print("  (the delivery note already uses that one for these)")

    # One order, item by item
    if order_no:
        hits = list(db.collection("purchaseOrders").where("number", "==", order_no).limit(1).stream())
        if not hits:
            print(f"\nOrder {order_no} not found (check the number exactly as shown in the app).")
        else:
            o = hits[0].to_dict() or {}
            print(f"\nOrder {order_no}: {len(o.get('lines') or [])} items")
            for i, l in enumerate(o.get("lines") or [], 1):
                d = products.get(l.get("productId", ""))
                own = d.get("expiryDate") if d else None
                twin = None
                if not own and (l.get("sku") or "").strip():
                    for other in by_code[code_key(l.get("sku"))]:
                        if has_expiry(products[other]):
                            twin = products[other].get("expiryDate")
                            break
                where = ("product deleted" if d is None else
                         f"{companies.get(d.get('companyId', ''), '?')} / {stores.get(d.get('storeId', ''), '?')}")
                exp = own or twin or l.get("expiryDate")
                src = "product" if own else ("same barcode elsewhere" if twin else ("saved on the order" if l.get("expiryDate") else "NONE"))
                shown = exp.strftime("%d/%m/%Y") if hasattr(exp, "strftime") else "-"
                print(f"  {i:2}. {str(l.get('productName', ''))[:40]:40} {str(l.get('sku', '')):15} expiry {shown:10} ({src}; {where})")

    # Excel list of products without an expiry date
    wb = Workbook()
    ws = wb.active
    ws.title = "Missing expiry"
    ws.append(["Product", "Barcode", "Company", "Storage unit", "Quantity", "Batch code"])
    for c in ws[1]:
        c.font = Font(bold=True)
    rows = sorted(
        ([d.get("name", ""), str(d.get("sku") or ""), companies.get(d.get("companyId", ""), ""),
          stores.get(d.get("storeId", ""), ""), int(d.get("quantity") or 0), d.get("batchCode") or ""]
         for d in products.values() if not has_expiry(d)),
        key=lambda r: (r[2].lower(), r[3].lower(), r[0].lower()),
    )
    for r in rows:
        ws.append(r)
    for row in ws.iter_rows(min_row=2):
        row[1].number_format = "@"
    for col, w in zip("ABCDEF", [45, 18, 22, 20, 10, 14]):
        ws.column_dimensions[col].width = w
    out = Path(f"missing_expiry_{dt.date.today():%Y-%m-%d}.xlsx").resolve()
    wb.save(out)
    print(f"\nList of products without an expiry date saved to: {out}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
