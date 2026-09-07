FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY worker.py .
# Same non-root pattern as app/backend/Dockerfile.
RUN useradd --uid 1000 --create-home appuser
USER appuser
EXPOSE 5002
CMD ["python", "worker.py"]
