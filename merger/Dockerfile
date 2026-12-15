FROM python:3.12-slim

RUN apt-get update && \
    apt-get install -y --no-install-recommends tzdata && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY merger.py /app/merger.py

CMD ["python3", "-u", "/app/merger.py"]
