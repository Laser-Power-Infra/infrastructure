FROM python:3.12-slim

ENV TZ=Asia/Kolkata PYTHONUNBUFFERED=1

RUN apt-get update \
    && apt-get install -y --no-install-recommends tzdata \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY gmail_takeout.py .

# One-shot: Ofelia job-run starts this container on schedule
ENTRYPOINT ["python", "/app/gmail_takeout.py"]
