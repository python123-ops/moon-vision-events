ARG PYTHON_IMAGE=public.ecr.aws/docker/library/python:3.12-slim-bookworm
FROM ${PYTHON_IMAGE} AS builder
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git gcc libc6-dev libssl-dev && \
    rm -rf /var/lib/apt/lists/*
ENV MOON_HOME=/opt/moon
ENV PATH=/opt/moon/bin:$PATH
WORKDIR /src
COPY scripts/install-moon.sh scripts/
RUN bash scripts/install-moon.sh /opt/moon
COPY moon.mod ./
RUN moon update
COPY src src/
RUN moon build --release --target native

FROM ${PYTHON_IMAGE}
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates libssl3 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt && \
    mkdir -p /state /fixtures /reports && chown 10001:10001 /state /fixtures /reports
COPY --from=builder /src/_build/native/release/build/cmd/cmd.exe /usr/local/bin/moon-vision-events
COPY scripts scripts/
COPY examples examples/
COPY web web/
COPY verification/negative-v10.json verification/
USER 10001:10001
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/moon-vision-events"]
