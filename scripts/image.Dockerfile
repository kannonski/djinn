# scripts/image.sh builds the context: bin/ (seyir, x86-64-v2|v3|v4/),
# lib/ (ONNX Runtime) and fetch-weights.sh.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

RUN apt-get update \
 && apt-get install -y --no-install-recommends libopenblas0 curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY lib/ /usr/local/lib/
RUN ln -s libonnxruntime.so.1.32.0 /usr/local/lib/libonnxruntime.so && ldconfig
COPY bin/seyir /opt/seyir/bin/seyir
COPY bin/x86-64-v2/ /opt/seyir/bin/x86-64-v2/
COPY bin/x86-64-v3/ /opt/seyir/bin/x86-64-v3/
COPY bin/x86-64-v4/ /opt/seyir/bin/x86-64-v4/
COPY fetch-weights.sh /opt/seyir/

RUN useradd --uid 1000 --create-home seyir
USER 1000
ENV HOME=/home/seyir
ENTRYPOINT ["/opt/seyir/bin/seyir"]
CMD ["--analyse", "/music"]
