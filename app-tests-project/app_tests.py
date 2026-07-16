#!/usr/bin/env python3
"""
Script di Test Applicativi
==========================
Test automatizzati per verificare il corretto funzionamento
di un'applicazione web/API.

Utilizzo:
    python app_tests.py [--url URL_BASE] [--timeout SECONDI] [--verbose]

Esempio:
    python app_tests.py --url http://localhost:8080 --timeout 10 --verbose
"""

import argparse
import json
import logging
import socket
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime
from enum import Enum
from typing import Any, Optional
from urllib.request import urlopen, Request
from urllib.error import URLError, HTTPError


# ============================================================
# CONFIGURAZIONE
# ============================================================

class TestStatus(Enum):
    PASSED = "PASSED"
    FAILED = "FAILED"
    SKIPPED = "SKIPPED"
    ERROR = "ERROR"


@dataclass
class TestResult:
    """Risultato di un singolo test."""
    name: str
    status: TestStatus
    duration_ms: float = 0.0
    message: str = ""
    details: dict = field(default_factory=dict)


@dataclass
class TestSuite:
    """Suite completa dei risultati dei test."""
    results: list = field(default_factory=list)
    start_time: Optional[datetime] = None
    end_time: Optional[datetime] = None

    @property
    def total(self) -> int:
        return len(self.results)

    @property
    def passed(self) -> int:
        return sum(1 for r in self.results if r.status == TestStatus.PASSED)

    @property
    def failed(self) -> int:
        return sum(1 for r in self.results if r.status == TestStatus.FAILED)

    @property
    def errors(self) -> int:
        return sum(1 for r in self.results if r.status == TestStatus.ERROR)

    @property
    def skipped(self) -> int:
        return sum(1 for r in self.results if r.status == TestStatus.SKIPPED)

    @property
    def success_rate(self) -> float:
        if self.total == 0:
            return 0.0
        return (self.passed / self.total) * 100


# ============================================================
# CLASSE PRINCIPALE DEI TEST
# ============================================================

class ApplicationTester:
    """Classe principale per eseguire test applicativi."""

    def __init__(self, base_url: str, timeout: int = 30, verbose: bool = False):
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.verbose = verbose
        self.suite = TestSuite()
        self.logger = self._setup_logger()

    def _setup_logger(self) -> logging.Logger:
        logger = logging.getLogger("AppTester")
        level = logging.DEBUG if self.verbose else logging.INFO
        logger.setLevel(level)
        handler = logging.StreamHandler()
        formatter = logging.Formatter(
            "%(asctime)s [%(levelname)s] %(message)s",
            datefmt="%Y-%m-%d %H:%M:%S"
        )
        handler.setFormatter(formatter)
        logger.addHandler(handler)
        return logger

    def _make_request(self, path: str, method: str = "GET",
                      data: Optional[bytes] = None,
                      headers: Optional[dict] = None) -> tuple:
        """Effettua una richiesta HTTP e ritorna (status_code, response_body, headers)."""
        url = f"{self.base_url}{path}"
        req_headers = {"User-Agent": "AppTester/1.0"}
        if headers:
            req_headers.update(headers)

        request = Request(url, data=data, headers=req_headers, method=method)

        try:
            response = urlopen(request, timeout=self.timeout)
            body = response.read().decode("utf-8", errors="replace")
            return response.status, body, dict(response.headers)
        except HTTPError as e:
            body = e.read().decode("utf-8", errors="replace") if e.fp else ""
            return e.code, body, dict(e.headers) if e.headers else {}
        except URLError as e:
            raise ConnectionError(f"Impossibile connettersi a {url}: {e.reason}")

    def _run_test(self, test_func, test_name: str) -> TestResult:
        """Wrapper per eseguire un singolo test con gestione errori e timing."""
        self.logger.info(f"Esecuzione: {test_name}")
        start = time.time()

        try:
            result = test_func()
            result.duration_ms = (time.time() - start) * 1000

            if result.status == TestStatus.PASSED:
                self.logger.info(f"  ✅ {test_name} - PASSED ({result.duration_ms:.1f}ms)")
            elif result.status == TestStatus.FAILED:
                self.logger.warning(f"  ❌ {test_name} - FAILED: {result.message}")
            elif result.status == TestStatus.SKIPPED:
                self.logger.info(f"  ⏭️  {test_name} - SKIPPED: {result.message}")

        except Exception as e:
            duration = (time.time() - start) * 1000
            result = TestResult(
                name=test_name,
                status=TestStatus.ERROR,
                duration_ms=duration,
                message=str(e)
            )
            self.logger.error(f"  💥 {test_name} - ERROR: {e}")

        self.suite.results.append(result)
        return result

    # ============================================================
    # TEST: CONNETTIVITA' E RAGGIUNGIBILITA'
    # ============================================================

    def test_dns_resolution(self) -> TestResult:
        """Verifica la risoluzione DNS dell'host."""
        from urllib.parse import urlparse
        parsed = urlparse(self.base_url)
        hostname = parsed.hostname

        try:
            ip = socket.gethostbyname(hostname)
            return TestResult(
                name="DNS Resolution",
                status=TestStatus.PASSED,
                message=f"{hostname} -> {ip}",
                details={"hostname": hostname, "ip": ip}
            )
        except socket.gaierror as e:
            return TestResult(
                name="DNS Resolution",
                status=TestStatus.FAILED,
                message=f"Impossibile risolvere {hostname}: {e}"
            )

    def test_tcp_connectivity(self) -> TestResult:
        """Verifica la connettività TCP sulla porta dell'applicazione."""
        from urllib.parse import urlparse
        parsed = urlparse(self.base_url)
        hostname = parsed.hostname
        port = parsed.port or (443 if parsed.scheme == "https" else 80)

        try:
            sock = socket.create_connection((hostname, port), timeout=self.timeout)
            sock.close()
            return TestResult(
                name="TCP Connectivity",
                status=TestStatus.PASSED,
                message=f"Connessione a {hostname}:{port} riuscita",
                details={"host": hostname, "port": port}
            )
        except (socket.timeout, socket.error) as e:
            return TestResult(
                name="TCP Connectivity",
                status=TestStatus.FAILED,
                message=f"Connessione a {hostname}:{port} fallita: {e}"
            )

    # ============================================================
    # TEST: ENDPOINT HTTP
    # ============================================================

    def test_homepage_status(self) -> TestResult:
        """Verifica che la homepage risponda con HTTP 200."""
        status_code, body, headers = self._make_request("/")
        if status_code == 200:
            return TestResult(
                name="Homepage Status",
                status=TestStatus.PASSED,
                message=f"HTTP {status_code}",
                details={"status_code": status_code, "content_length": len(body)}
            )
        else:
            return TestResult(
                name="Homepage Status",
                status=TestStatus.FAILED,
                message=f"Atteso HTTP 200, ricevuto HTTP {status_code}",
                details={"status_code": status_code}
            )

    def test_health_endpoint(self) -> TestResult:
        """Verifica l'endpoint di health check (/health o /api/health)."""
        for path in ["/health", "/api/health", "/healthz", "/status"]:
            try:
                status_code, body, headers = self._make_request(path)
                if status_code == 200:
                    return TestResult(
                        name="Health Endpoint",
                        status=TestStatus.PASSED,
                        message=f"{path} risponde con HTTP 200",
                        details={"path": path, "response": body[:200]}
                    )
            except ConnectionError:
                continue

        return TestResult(
            name="Health Endpoint",
            status=TestStatus.FAILED,
            message="Nessun endpoint di health trovato (/health, /api/health, /healthz, /status)"
        )

    def test_api_response_format(self) -> TestResult:
        """Verifica che le API rispondano in formato JSON valido."""
        for path in ["/api", "/api/v1", "/api/health"]:
            try:
                status_code, body, headers = self._make_request(path)
                if status_code == 200:
                    try:
                        json.loads(body)
                        return TestResult(
                            name="API Response Format",
                            status=TestStatus.PASSED,
                            message=f"{path} ritorna JSON valido",
                            details={"path": path, "content_type": headers.get("Content-Type", "")}
                        )
                    except json.JSONDecodeError:
                        pass
            except ConnectionError:
                continue

        return TestResult(
            name="API Response Format",
            status=TestStatus.SKIPPED,
            message="Nessun endpoint API trovato per verificare il formato JSON"
        )

    # ============================================================
    # TEST: PERFORMANCE
    # ============================================================

    def test_response_time(self, max_ms: float = 2000) -> TestResult:
        """Verifica che il tempo di risposta sia sotto la soglia."""
        start = time.time()
        try:
            self._make_request("/")
            elapsed_ms = (time.time() - start) * 1000

            if elapsed_ms <= max_ms:
                return TestResult(
                    name="Response Time",
                    status=TestStatus.PASSED,
                    message=f"Tempo di risposta: {elapsed_ms:.1f}ms (soglia: {max_ms}ms)",
                    details={"elapsed_ms": elapsed_ms, "threshold_ms": max_ms}
                )
            else:
                return TestResult(
                    name="Response Time",
                    status=TestStatus.FAILED,
                    message=f"Tempo di risposta: {elapsed_ms:.1f}ms supera la soglia di {max_ms}ms",
                    details={"elapsed_ms": elapsed_ms, "threshold_ms": max_ms}
                )
        except ConnectionError as e:
            return TestResult(
                name="Response Time",
                status=TestStatus.ERROR,
                message=str(e)
            )

    def test_concurrent_requests(self, num_requests: int = 5) -> TestResult:
        """Verifica che l'applicazione gestisca richieste concorrenti."""
        import concurrent.futures

        results = []
        start = time.time()

        def make_single_request():
            req_start = time.time()
            status_code, _, _ = self._make_request("/")
            return status_code, (time.time() - req_start) * 1000

        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=num_requests) as executor:
                futures = [executor.submit(make_single_request) for _ in range(num_requests)]
                for future in concurrent.futures.as_completed(futures):
                    results.append(future.result())

            total_time = (time.time() - start) * 1000
            success_count = sum(1 for code, _ in results if code == 200)
            avg_time = sum(t for _, t in results) / len(results)

            if success_count == num_requests:
                return TestResult(
                    name="Concurrent Requests",
                    status=TestStatus.PASSED,
                    message=f"{num_requests} richieste completate, tempo medio: {avg_time:.1f}ms",
                    details={
                        "total_requests": num_requests,
                        "successful": success_count,
                        "avg_response_ms": avg_time,
                        "total_time_ms": total_time
                    }
                )
            else:
                return TestResult(
                    name="Concurrent Requests",
                    status=TestStatus.FAILED,
                    message=f"Solo {success_count}/{num_requests} richieste riuscite",
                    details={"successful": success_count, "total": num_requests}
                )
        except Exception as e:
            return TestResult(
                name="Concurrent Requests",
                status=TestStatus.ERROR,
                message=str(e)
            )

    # ============================================================
    # TEST: SICUREZZA
    # ============================================================

    def test_security_headers(self) -> TestResult:
        """Verifica la presenza degli header di sicurezza."""
        try:
            _, _, headers = self._make_request("/")
        except ConnectionError as e:
            return TestResult(
                name="Security Headers",
                status=TestStatus.ERROR,
                message=str(e)
            )

        required_headers = {
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": None,  # Qualsiasi valore
            "Strict-Transport-Security": None,
            "X-XSS-Protection": None,
        }

        missing = []
        present = []

        for header, expected_value in required_headers.items():
            value = headers.get(header)
            if value is None:
                # Prova con lowercase
                value = headers.get(header.lower())

            if value is None:
                missing.append(header)
            elif expected_value and value.lower() != expected_value.lower():
                missing.append(f"{header} (valore errato: {value})")
            else:
                present.append(header)

        if not missing:
            return TestResult(
                name="Security Headers",
                status=TestStatus.PASSED,
                message="Tutti gli header di sicurezza sono presenti",
                details={"present": present}
            )
        else:
            return TestResult(
                name="Security Headers",
                status=TestStatus.FAILED,
                message=f"Header mancanti: {', '.join(missing)}",
                details={"missing": missing, "present": present}
            )

    def test_no_server_info_leak(self) -> TestResult:
        """Verifica che il server non esponga informazioni sensibili."""
        try:
            _, _, headers = self._make_request("/")
        except ConnectionError as e:
            return TestResult(
                name="Server Info Leak",
                status=TestStatus.ERROR,
                message=str(e)
            )

        sensitive_headers = ["Server", "X-Powered-By", "X-AspNet-Version"]
        leaked = {}

        for header in sensitive_headers:
            value = headers.get(header) or headers.get(header.lower())
            if value:
                leaked[header] = value

        if not leaked:
            return TestResult(
                name="Server Info Leak",
                status=TestStatus.PASSED,
                message="Nessuna informazione sensibile esposta negli header"
            )
        else:
            return TestResult(
                name="Server Info Leak",
                status=TestStatus.FAILED,
                message=f"Informazioni esposte: {leaked}",
                details={"leaked_headers": leaked}
            )

    # ============================================================
    # TEST: GESTIONE ERRORI
    # ============================================================

    def test_404_handling(self) -> TestResult:
        """Verifica la corretta gestione delle pagine non trovate."""
        try:
            status_code, body, _ = self._make_request("/pagina-inesistente-test-xyz-12345")
            if status_code == 404:
                return TestResult(
                    name="404 Handling",
                    status=TestStatus.PASSED,
                    message="Pagina non trovata gestita correttamente (HTTP 404)",
                    details={"status_code": status_code}
                )
            else:
                return TestResult(
                    name="404 Handling",
                    status=TestStatus.FAILED,
                    message=f"Atteso HTTP 404, ricevuto HTTP {status_code}",
                    details={"status_code": status_code}
                )
        except ConnectionError as e:
            return TestResult(
                name="404 Handling",
                status=TestStatus.ERROR,
                message=str(e)
            )

    def test_method_not_allowed(self) -> TestResult:
        """Verifica la gestione dei metodi HTTP non supportati."""
        try:
            status_code, _, _ = self._make_request("/", method="DELETE")
            if status_code in (405, 403, 404, 501):
                return TestResult(
                    name="Method Not Allowed",
                    status=TestStatus.PASSED,
                    message=f"Metodo DELETE gestito correttamente (HTTP {status_code})"
                )
            else:
                return TestResult(
                    name="Method Not Allowed",
                    status=TestStatus.FAILED,
                    message=f"Risposta inattesa per DELETE /: HTTP {status_code}"
                )
        except ConnectionError as e:
            return TestResult(
                name="Method Not Allowed",
                status=TestStatus.ERROR,
                message=str(e)
            )

    # ============================================================
    # TEST: CONTENUTO
    # ============================================================

    def test_content_not_empty(self) -> TestResult:
        """Verifica che la risposta della homepage non sia vuota."""
        try:
            status_code, body, _ = self._make_request("/")
            if body and len(body.strip()) > 0:
                return TestResult(
                    name="Content Not Empty",
                    status=TestStatus.PASSED,
                    message=f"Contenuto presente ({len(body)} bytes)",
                    details={"content_length": len(body)}
                )
            else:
                return TestResult(
                    name="Content Not Empty",
                    status=TestStatus.FAILED,
                    message="La risposta e' vuota"
                )
        except ConnectionError as e:
            return TestResult(
                name="Content Not Empty",
                status=TestStatus.ERROR,
                message=str(e)
            )

    def test_content_type_header(self) -> TestResult:
        """Verifica che l'header Content-Type sia presente e corretto."""
        try:
            _, _, headers = self._make_request("/")
            content_type = headers.get("Content-Type") or headers.get("content-type")

            if content_type:
                return TestResult(
                    name="Content-Type Header",
                    status=TestStatus.PASSED,
                    message=f"Content-Type: {content_type}",
                    details={"content_type": content_type}
                )
            else:
                return TestResult(
                    name="Content-Type Header",
                    status=TestStatus.FAILED,
                    message="Header Content-Type mancante"
                )
        except ConnectionError as e:
            return TestResult(
                name="Content-Type Header",
                status=TestStatus.ERROR,
                message=str(e)
            )

    # ============================================================
    # ESECUZIONE SUITE DI TEST
    # ============================================================

    def run_all_tests(self) -> TestSuite:
        """Esegue tutti i test e restituisce la suite dei risultati."""
        self.suite = TestSuite(start_time=datetime.now())

        self.logger.info("=" * 60)
        self.logger.info("INIZIO SUITE DI TEST APPLICATIVI")
        self.logger.info(f"Target: {self.base_url}")
        self.logger.info(f"Timeout: {self.timeout}s")
        self.logger.info("=" * 60)

        # Test di connettivita'
        self.logger.info("\n📡 TEST DI CONNETTIVITA'")
        self.logger.info("-" * 40)
        self._run_test(self.test_dns_resolution, "DNS Resolution")
        self._run_test(self.test_tcp_connectivity, "TCP Connectivity")

        # Test HTTP
        self.logger.info("\n🌐 TEST ENDPOINT HTTP")
        self.logger.info("-" * 40)
        self._run_test(self.test_homepage_status, "Homepage Status")
        self._run_test(self.test_health_endpoint, "Health Endpoint")
        self._run_test(self.test_api_response_format, "API Response Format")

        # Test Performance
        self.logger.info("\n⚡ TEST DI PERFORMANCE")
        self.logger.info("-" * 40)
        self._run_test(self.test_response_time, "Response Time")
        self._run_test(self.test_concurrent_requests, "Concurrent Requests")

        # Test Sicurezza
        self.logger.info("\n🔒 TEST DI SICUREZZA")
        self.logger.info("-" * 40)
        self._run_test(self.test_security_headers, "Security Headers")
        self._run_test(self.test_no_server_info_leak, "Server Info Leak")

        # Test Gestione Errori
        self.logger.info("\n⚠️  TEST GESTIONE ERRORI")
        self.logger.info("-" * 40)
        self._run_test(self.test_404_handling, "404 Handling")
        self._run_test(self.test_method_not_allowed, "Method Not Allowed")

        # Test Contenuto
        self.logger.info("\n📄 TEST CONTENUTO")
        self.logger.info("-" * 40)
        self._run_test(self.test_content_not_empty, "Content Not Empty")
        self._run_test(self.test_content_type_header, "Content-Type Header")

        self.suite.end_time = datetime.now()
        return self.suite

    def print_summary(self):
        """Stampa un riepilogo della suite di test."""
        suite = self.suite
        duration = (suite.end_time - suite.start_time).total_seconds() if suite.end_time else 0

        print("\n" + "=" * 60)
        print("RIEPILOGO TEST APPLICATIVI")
        print("=" * 60)
        print(f"  Target:          {self.base_url}")
        print(f"  Data esecuzione: {suite.start_time.strftime('%Y-%m-%d %H:%M:%S') if suite.start_time else 'N/A'}")
        print(f"  Durata totale:   {duration:.2f}s")
        print("-" * 60)
        print(f"  Totale test:     {suite.total}")
        print(f"  ✅ Passati:      {suite.passed}")
        print(f"  ❌ Falliti:      {suite.failed}")
        print(f"  💥 Errori:       {suite.errors}")
        print(f"  ⏭️  Saltati:      {suite.skipped}")
        print(f"  Tasso successo:  {suite.success_rate:.1f}%")
        print("=" * 60)

        # Dettaglio test falliti
        failed_tests = [r for r in suite.results if r.status in (TestStatus.FAILED, TestStatus.ERROR)]
        if failed_tests:
            print("\n⚠️  DETTAGLIO FALLIMENTI:")
            print("-" * 60)
            for result in failed_tests:
                icon = "❌" if result.status == TestStatus.FAILED else "💥"
                print(f"  {icon} {result.name}: {result.message}")

        print()

    def export_json(self, filepath: str = "test_results.json"):
        """Esporta i risultati in formato JSON."""
        data = {
            "target": self.base_url,
            "execution_time": self.suite.start_time.isoformat() if self.suite.start_time else None,
            "duration_seconds": (self.suite.end_time - self.suite.start_time).total_seconds()
                if self.suite.end_time else 0,
            "summary": {
                "total": self.suite.total,
                "passed": self.suite.passed,
                "failed": self.suite.failed,
                "errors": self.suite.errors,
                "skipped": self.suite.skipped,
                "success_rate": self.suite.success_rate
            },
            "results": [
                {
                    "name": r.name,
                    "status": r.status.value,
                    "duration_ms": r.duration_ms,
                    "message": r.message,
                    "details": r.details
                }
                for r in self.suite.results
            ]
        }

        with open(filepath, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2, ensure_ascii=False)

        self.logger.info(f"Risultati esportati in: {filepath}")


# ============================================================
# ENTRY POINT
# ============================================================

def main():
    parser = argparse.ArgumentParser(
        description="Script di Test Applicativi - Verifica funzionamento applicazione web/API",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Esempi di utilizzo:
  %(prog)s --url http://localhost:8080
  %(prog)s --url https://api.example.com --timeout 15 --verbose
  %(prog)s --url http://myapp.local:3000 --export results.json
        """
    )

    parser.add_argument(
        "--url", "-u",
        default="http://localhost:8080",
        help="URL base dell'applicazione da testare (default: http://localhost:8080)"
    )
    parser.add_argument(
        "--timeout", "-t",
        type=int,
        default=30,
        help="Timeout in secondi per le richieste (default: 30)"
    )
    parser.add_argument(
        "--verbose", "-v",
        action="store_true",
        help="Abilita output dettagliato (debug)"
    )
    parser.add_argument(
        "--export", "-e",
        type=str,
        default=None,
        help="Esporta risultati in file JSON (es: results.json)"
    )

    args = parser.parse_args()

    # Creazione ed esecuzione tester
    tester = ApplicationTester(
        base_url=args.url,
        timeout=args.timeout,
        verbose=args.verbose
    )

    try:
        tester.run_all_tests()
    except KeyboardInterrupt:
        print("\n\nTest interrotti dall'utente.")
        sys.exit(130)

    # Stampa riepilogo
    tester.print_summary()

    # Esportazione JSON (opzionale)
    if args.export:
        tester.export_json(args.export)

    # Exit code basato sui risultati
    if tester.suite.failed > 0 or tester.suite.errors > 0:
        sys.exit(1)
    sys.exit(0)


if __name__ == "__main__":
    main()
