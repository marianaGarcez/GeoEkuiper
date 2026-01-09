# Copyright 2021 EMQ Technologies Co., Ltd.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

ARG GO_VERSION=1.18.5
FROM ghcr.io/lf-edge/ekuiper/base:$GO_VERSION-alpine AS builder

RUN apk add --no-cache geos-dev zip

COPY . /go/kuiper

WORKDIR /go/kuiper

# Ensure go.sum is complete before building.
# (Some base images set -mod=readonly; force mod mode here.)
ENV GOFLAGS="-mod=mod"
RUN go mod download

# For the benchmark runner we don't need EdgeX support; building without it
# avoids pulling extra optional dependencies.
RUN make build_without_edgex

# Build the custom geospatial UDF plugin (distanceKm, pointInPolygon, kNNAgg)
# and package it as a zip for offline installation inside the runtime image.
RUN mkdir -p /go/kuiper/_build/geospatial_plugin && \
    CGO_ENABLED=1 go build -trimpath -modfile extensions.mod --buildmode=plugin \
      -o /go/kuiper/_build/geospatial_plugin/geospatial.so \
      extensions/functions/geospatial/*.go && \
    cp extensions/functions/geospatial/geospatial.json /go/kuiper/_build/geospatial_plugin/ && \
    cd /go/kuiper/_build/geospatial_plugin && \
    zip -q -r geospatial.zip geospatial.so geospatial.json

FROM alpine:3.16

# Set environment vars
ENV MAINTAINER="emqx.io" \
    KUIPER_HOME="/kuiper" \
    KUIPER__BASIC__CONSOLELOG=true

# These vars are not persisted in the final image layer
ARG KUIPER_USER="kuiper"
ARG KUIPER_USER_ID="1001"

# (root) Add packages and "kuiper" user
RUN apk add --no-cache sed libzmq geos

WORKDIR ${KUIPER_HOME}

# Set appropriate ownership to allow binary full access to KUIPER_HOME dir
RUN adduser -DH -s /sbin/nologin -u ${KUIPER_USER_ID} ${KUIPER_USER} && \
    chown -Rh ${KUIPER_USER}:${KUIPER_USER} ${KUIPER_HOME} && \
    mkdir -p /usr/local/taos && \
    chown -Rh ${KUIPER_USER}:${KUIPER_USER} /usr/local/taos

# Run the kuiper process under the kuiper user
USER ${KUIPER_USER}

COPY --chown=${KUIPER_USER}:${KUIPER_USER} ./deploy/docker/docker-entrypoint.sh /usr/bin/docker-entrypoint.sh
COPY --chown=${KUIPER_USER}:${KUIPER_USER} --from=builder /go/kuiper/_build/kuiper-* /kuiper/
COPY --chown=${KUIPER_USER}:${KUIPER_USER} --from=builder /go/kuiper/_build/geospatial_plugin/geospatial.zip /kuiper/plugins/functions/geospatial.zip

RUN chmod 755 /usr/bin/docker-entrypoint.sh

VOLUME ["${KUIPER_HOME}/etc", "${KUIPER_HOME}/data", "${KUIPER_HOME}/plugins", "${KUIPER_HOME}/log"]
EXPOSE 9081 20498

ENTRYPOINT ["/usr/bin/docker-entrypoint.sh"]

CMD ["./bin/kuiperd"]
