FROM golang:1.27 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN go vet ./... && go test ./... \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/finance-api .
ADD https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /out/global-bundle.pem

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/finance-api /finance-api
COPY --from=build --chmod=0444 /out/global-bundle.pem /etc/ssl/rds/global-bundle.pem
#COPY --from=build /out/global-bundle.pem /etc/ssl/rds/global-bundle.pem
USER 65532:65532
EXPOSE 8080 9102
ENTRYPOINT ["/finance-api"]
