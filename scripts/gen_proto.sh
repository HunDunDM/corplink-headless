#!/usr/bin/env bash

set -eu

cd "$(dirname "$0")/.."
export GOBIN="$PWD/_tools/bin"
export PATH="$GOBIN:$PATH"

# Match the generators recorded in the checked-in Go files.
go install google.golang.org/protobuf/cmd/protoc-gen-go@v1.36.6
go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@v1.5.1

protoc \
    --go_out=. --go_opt=paths=source_relative \
    --go-grpc_out=. --go-grpc_opt=paths=source_relative \
    pkg/proto/server.proto
