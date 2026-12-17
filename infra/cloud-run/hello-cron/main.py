import datetime

import functions_framework


@functions_framework.http
def hello_cron(request):
    """Minimal HTTP Cloud Run function for the Cloud Scheduler smoke test."""
    now = datetime.datetime.now(datetime.timezone.utc).isoformat()
    print(f"hello_cron triggered at {now}")
    return "ok", 200
