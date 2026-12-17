# Generator skeleton

`populate.py` is a minimal deterministic background-population smoke test. It uses the `thesis_loader` role, reads the `simulation` row from `config`, and inserts customers, accounts, transactions, and a `runs` row. Laundering cases and `tx_labels` are intentionally not implemented yet.

## Required environment variables

- `AML_DB_HOST`: public IP or hostname of `aml-db`
- `AML_DB_PASSWORD`: password for `thesis_loader`

Optional:

- `AML_DB_NAME` (default `aml`)
- `AML_DB_USER` (default `thesis_loader`)

Do not commit passwords or put them in this repository.

## Run

Run from an allowlisted network, such as the `aml-dev` Databricks cluster. An arbitrary home IP is not in the Cloud SQL authorized-networks list.

```bash
python -m pip install -r requirements.txt
python populate.py --customers 10 --transactions 50
```

Expected output ends with `run_id=<n>` and the inserted row counts. The script uses the `seed_bg` value from `config`, so repeated runs with the same code and arguments produce the same generated values, but they still insert new rows.
