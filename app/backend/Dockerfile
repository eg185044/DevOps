FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
# Runs as a dedicated non-root user rather than root or the base image's
# default - matches the least-privilege principle applied everywhere else
# in this project (IAM policies, security groups).
RUN useradd --uid 1000 --create-home appuser
USER appuser
EXPOSE 5000
CMD ["python", "app.py"]
