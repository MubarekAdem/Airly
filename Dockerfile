FROM ghcr.io/cirruslabs/flutter:stable AS build

WORKDIR /app

COPY pubspec.yaml pubspec.lock ./
RUN flutter pub get

COPY lib/ lib/
COPY web/ web/
COPY assets/ assets/
COPY tool/serve_web.dart tool/serve_web.dart

RUN flutter build web --release --no-web-resources-cdn && dart compile exe tool/serve_web.dart -o /app/server

FROM debian:bookworm-slim

WORKDIR /app
COPY --from=build /app/build/web ./build/web
COPY --from=build /app/server ./server

ENV PORT=8080
EXPOSE 8080

CMD ["/bin/sh", "-c", "./server ${PORT:-8080}"]
