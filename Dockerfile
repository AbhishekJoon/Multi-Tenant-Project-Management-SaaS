# Production: build in the hosting provider; no local Docker services are required.
FROM node:24-alpine AS web
WORKDIR /web
COPY frontend/package.json frontend/package-lock.json ./
RUN npm ci
COPY frontend/ ./
RUN npm run build

FROM maven:3.9.11-eclipse-temurin-21 AS build
WORKDIR /build
COPY backend/pom.xml ./
COPY backend/src/ ./src/
COPY --from=web /web/dist/ ./src/main/resources/static/
RUN mvn -B -ntp package -DskipTests

FROM eclipse-temurin:21-jre-jammy
RUN useradd --system --uid 10001 app
WORKDIR /app
COPY --from=build /build/target/teamflow-0.1.0-SNAPSHOT.jar ./app.jar
COPY --chmod=755 scripts/start-production.sh ./start-production.sh
ENV SPRING_PROFILES_ACTIVE=supabase,production \
    JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=65.0 -XX:+ExitOnOutOfMemoryError"
USER app
EXPOSE 8080
ENTRYPOINT ["/app/start-production.sh"]
