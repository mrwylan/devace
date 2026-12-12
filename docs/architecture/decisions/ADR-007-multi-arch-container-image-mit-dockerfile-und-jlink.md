# ADR-007: Multi-Arch-Container-Image mit dreistufigem Dockerfile, jlink und nativen GitHub-Actions-Runnern

**Status:** Accepted  
**Date:** 2026-12-12  
**Requirements:** NFR-013, NFR-014, NFR-015, NFR-008, C-009

## Context

Das deploybare Container-Image von devace muss die 64-Bit-Plattformen `linux/amd64` und `linux/arm64` über ein
kombiniertes Multi-Arch-Manifest unterstützen (NFR-013), eine schlanke Laufzeitschicht ohne Anwendungsartefakt von
höchstens 80 MB sowie eine komprimierte Gesamtgröße von höchstens 180 MB je Plattform einhalten und mit einem
Standard-Heap von höchstens 192 MB starten (NFR-014), vollständig unter einem unprivilegierten Betriebssystem-Benutzer
laufen (NFR-015) und ausschließlich auf kommerziell uneingeschränkten Open-Source-Komponenten beruhen (C-009).
Gleichzeitig muss der Standard-Heap im Betrieb anpassbar bleiben, damit 50 gleichzeitige Assessments (NFR-008) nicht an
einer festen Speichergrenze scheitern.

Bisher verlangt `CLAUDE.md` (§1, §3, §4) Spring-Boot-Buildpacks (`spring-boot:build-image`) und schließt ein
handgepflegtes `Dockerfile` ohne akzeptierten ADR aus. Buildpacks erzeugen auf einem einzelnen `ubuntu-24.04`-Runner
standardmäßig nur ein `linux/amd64`-Image auf Basis einer vollständigen Paketo-/Ubuntu-Laufzeit und erlauben keine
schlanke Alpine-Laufzeit mit per `jdeps` und `jlink` zugeschnittener Java-25-Laufzeitumgebung.

Die Anwendung nutzt Vaadin 25 Flow und muss für den Produktivbetrieb mit dem Maven-Profil `-Pproduction` gebaut werden
(`vaadin:prepare-frontend` und `vaadin:build-frontend`), da der Container sonst im Entwicklungsmodus abbricht. Auf
Alpine Linux (musl libc) benötigt der Vite-/npm-Build von Vaadin systemseitiges `nodejs` und `npm`. Zudem ruft devace
OpenRouter über HTTPS und ein SMTP-System über STARTTLS auf, weshalb die Laufzeitumgebung neben den von `jdeps`
erkannten Modulen auch `jdk.crypto.ec` für TLS-Verbindungen benötigt.

## Decision

- Spring-Boot-Buildpacks werden durch ein dreistufiges Multi-Plattform-`Dockerfile` samt `.dockerignore` ersetzt:
  1. **Stage 1 (`--platform=$BUILDPLATFORM eclipse-temurin:25-jdk-alpine`):** Installiert `nodejs` und `npm` (MIT) für
     den Vaadin-Frontend-Build und kompiliert das Spring-Boot-Fat-JAR genau einmal auf der Host-Architektur mit
     `./mvnw -B -Pproduction package -DskipTests`.
  2. **Stage 2 (`eclipse-temurin:25-jdk-alpine`, Zielarchitektur `linux/amd64` bzw. `linux/arm64`):** Analysiert das
     erzeugte Fat-JAR mit `jdeps` (Multi-Release 25), ergänzt die Dienstmodule für TLS (`jdk.crypto.ec`) und erzeugt mit
     `jlink` eine minimale, architekturspezifische Java-25-Laufzeitumgebung (Eclipse Temurin, GPLv2 mit Classpath
     Exception).
  3. **Stage 3 (`alpine:3.21`, MIT):** Übernimmt ausschließlich die maßgeschneiderte JRE und das Fat-JAR, legt einen
     unprivilegierten Benutzer `devace` an (NFR-015) und startet die Anwendung mit den Standard-JVM-Optionen
     `-XX:+UseSerialGC -Xms32m -Xmx192m` über die überschreibbare Umgebungsvariable `JAVA_OPTS` (NFR-014, NFR-008).
- Der bisherige `image`-Job aus `.github/workflows/build.yml` wird entfernt; `build.yml` führt weiterhin `verify` aus.
- Ein eigener Workflow `.github/workflows/build-multiarch.yml` baut die Plattform-Images nativ ohne QEMU-Emulation in
  einer Runner-Matrix (`ubuntu-24.04` für `linux/amd64`, `ubuntu-24.04-arm` für `linux/arm64`) mit plattformgetrennten
  GitHub-Actions-Cache-Scopes (`scope=linux-amd64` und `scope=linux-arm64`).
- Veröffentlicht wird ausschließlich bei Pushes auf `main` und auf SemVer-Tags `v*.*.*` (Pull Requests bauen zur
  Prüfung ohne Push, keine Veröffentlichung für Feature-Branches). Die Architektur-Images werden per Digest mit
  `GITHUB_TOKEN` (`packages: write`) nach `ghcr.io` gepusht; ein anschließender `merge`-Job erzeugt mit
  `docker buildx imagetools create` die kombinierte Multi-Arch-Manifest-Liste mit Commit-SHA-, Branch- (`main`) bzw.
  SemVer-Tags (nie `latest` allein).
- Alle Third-Party-Actions in `build-multiarch.yml` bleiben gemäß `CLAUDE.md` §3 auf volle Commit-SHAs gepinnt und
  erhalten minimale Job-Berechtigungen.
- `CLAUDE.md` (§1, §2.4, §3, §4) und `README.md` werden entsprechend angepasst.

## Consequences

- **Einfacher:** Native `linux/amd64`- und `linux/arm64`-Images entstehen ohne langsame QEMU-Emulation mit eigenem
  Layer-Cache je Plattform und voller Kontrolle über die eingesetzten Open-Source-Lizenzen (C-009).
- **Einfacher:** Durch `jdeps`/`jlink` und `alpine:3.21` schrumpft der Laufzeit-Overhead gegenüber einer vollständigen
  JDK-/Ubuntu-Laufzeit deutlich; `JAVA_OPTS` erlaubt bei Bedarf mehr Heap für Lasttests zu NFR-008.
- **Schwerer:** Das `Dockerfile` muss vom Team gepflegt werden. Neue Bibliotheken, die per Reflection oder ServiceLoader
  weitere JDK-Module benötigen, müssen bei Upgrades geprüft werden.
- **Schwerer:** Das Anwendungs-Fat-JAR (129,5 MB auf `linux/amd64`) wird maßgeblich durch das transitive
  `openai-java-core`-SDK (68,5 MB, siehe ADR-002) sowie Vaadin-25-Produktions-Assets, jOOQ und OpenPDF geprägt. Die
  Laufzeitschicht (`alpine:3.21` 8,5 MB + maßgeschneiderte `jlink`-JRE 62,8 MB = 71,3 MB) liegt deutlich unter 80 MB;
  das komprimierte Gesamt-Image (168 MB) erfüllt die angepasste Grenze von 180 MB (NFR-014). Eine weitere Reduktion
  hängt vom Wegfall des transitiven OpenAI-SDK in künftigen Spring-AI-Versionen ab (ADR-002).
- **Alternatives considered:**
  - *Spring-Boot-Buildpacks (`spring-boot:build-image`):* Verworfen, da Multi-Arch-Builds (`amd64` + `arm64`), eine
    minimale Alpine-/`jlink`-Laufzeit und die feingranulare Lizenz- und Größenkontrolle nicht im geforderten Umfang
    erreicht werden.
  - *QEMU-Cross-Compilation auf einem einzelnen `amd64`-Runner:* Verworfen, da `jdeps`/`jlink` unter QEMU langsam und
    fehleranfällig sind; native GitHub-Actions-Runner (`ubuntu-24.04` und `ubuntu-24.04-arm`) vermeiden Emulation.
  - *Jib:* Verworfen, da Jib keine `jdeps`/`jlink`-Stufe für eine maßgeschneiderte Java-25-JRE unterstützt.
