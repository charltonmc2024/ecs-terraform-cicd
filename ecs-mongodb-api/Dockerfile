# Read-only MongoDB demo API. Non-root, no secrets baked in.
# Base image pinned by digest: python:3.14-slim index digest, CPython 3.14.10 (standard,
# not free-threaded). Python 3.14 matches the eruditiontx-services-mvp backend.
# Refresh the digest deliberately when taking base-image security updates, then rebuild
# and run the smoke test.
FROM python:3.14-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /app
# Hash-locked runtime dependencies (see requirements.in). Wheels only, so the build
# needs no compiler and cannot run a package's build script.
COPY requirements.txt ./
RUN pip install --require-hashes --only-binary=:all: -r requirements.txt
# Create the non-root user BEFORE copying source so ownership can be set on copy.
RUN useradd --create-home --uid 10001 appuser
# Host files may be mode 600; COPY would otherwise carry that through and appuser
# could not read them.
COPY --chown=appuser:appuser app ./app
# Files readable, directories traversable; no write bit added.
RUN chmod -R a+rX /app/app
USER appuser
# Port 8080 is fixed: the ECS task definition, target group and security groups use it.
# The app does not read PORT to choose the listen port, so none is exposed here.
EXPOSE 8080
# /health is unauthenticated and never touches MongoDB, so a database outage does not
# restart-loop the container. ECS and the ALB use their own checks; this one serves
# docker run and the CI smoke test. Standard library only (no curl in slim).
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=4)"]
# MONGODB_URI and API_KEY are provided at runtime (Secrets Manager in ECS),
# never built into the image.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8080"]
