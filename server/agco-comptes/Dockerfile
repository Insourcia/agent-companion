# Image du service de comptes de l'espace d'équipe Agent Companion.
FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /agco-comptes .

FROM alpine:3.22
RUN apk add --no-cache ca-certificates wget && adduser -D -H -u 10001 comptes
COPY --from=build /agco-comptes /usr/local/bin/agco-comptes
USER comptes
EXPOSE 8080
ENTRYPOINT ["agco-comptes"]
CMD ["serve"]
