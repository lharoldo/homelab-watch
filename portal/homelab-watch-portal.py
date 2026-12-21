#!/usr/bin/env python3
"""
homelab-watch - Portal Dashboard (Read-Only)
===========================================
Servidor HTTP leve para exibição do status em tempo real de um homelab.
Lê o estado gerado pelo `homelab-watch` em `/var/lib/homelab-watch/estado.json`
e exibe um painel web moderno com auto-refresh.

Porta: 8770
Lê só o estado.json: não executa nada, não tem formulário, não tem segredo.
"""

import json
import os
import sys
import time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

PORT = 8770
HOST = os.environ.get("PORTAL_HOST", "127.0.0.1")  # 0.0.0.0 só atrás de proxy com autenticação
ESTADO_JSON_PATH = "/var/lib/homelab-watch/estado.json"

HTML_TEMPLATE = """<!DOCTYPE html>
<html lang="pt-BR">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>homelab-watch - Dashboard</title>
    <style>
        :root {
            --bg-primary: #0f172a;
            --bg-card: #1e293b;
            --bg-card-hover: #334155;
            --text-main: #f8fafc;
            --text-muted: #94a3b8;
            --border-color: #334155;
            
            --color-ok: #10b981;
            --color-ok-bg: rgba(16, 185, 129, 0.15);
            --color-ok-border: #059669;
            
            --color-atencao: #f59e0b;
            --color-atencao-bg: rgba(245, 158, 11, 0.15);
            --color-atencao-border: #d97706;
            
            --color-critico: #ef4444;
            --color-critico-bg: rgba(239, 68, 68, 0.15);
            --color-critico-border: #dc2626;

            --color-desconhecido: #64748b;
        }

        * {
            box-sizing: border-box;
            margin: 0;
            padding: 0;
        }

        body {
            font-family: system-ui, -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, Cantarell, sans-serif;
            background-color: var(--bg-primary);
            color: var(--text-main);
            min-height: 100vh;
            padding: 1.5rem;
            line-height: 1.5;
        }

        .container {
            max-width: 1200px;
            margin: 0 auto;
        }

        /* Header */
        header {
            display: flex;
            justify-content: space-between;
            align-items: center;
            padding-bottom: 1.5rem;
            border-bottom: 1px solid var(--border-color);
            margin-bottom: 1.5rem;
        }

        .brand {
            display: flex;
            align-items: center;
            gap: 0.75rem;
            font-size: 1.5rem;
            font-weight: 700;
        }

        .pulse-dot {
            width: 12px;
            height: 12px;
            background-color: var(--color-ok);
            border-radius: 50%;
            display: inline-block;
            box-shadow: 0 0 0 0 rgba(16, 185, 129, 0.7);
            animation: pulse 2s infinite;
        }

        @keyframes pulse {
            0% {
                transform: scale(0.95);
                box-shadow: 0 0 0 0 rgba(16, 185, 129, 0.7);
            }
            70% {
                transform: scale(1);
                box-shadow: 0 0 0 10px rgba(16, 185, 129, 0);
            }
            100% {
                transform: scale(0.95);
                box-shadow: 0 0 0 0 rgba(16, 185, 129, 0);
            }
        }

        .freshness {
            color: var(--text-muted);
            font-size: 0.875rem;
            font-weight: 500;
        }

        /* Banner Status Geral */
        .banner {
            border-radius: 0.75rem;
            padding: 1.25rem 1.5rem;
            margin-bottom: 2rem;
            display: flex;
            align-items: center;
            gap: 1rem;
            font-size: 1.25rem;
            font-weight: 600;
            transition: all 0.3s ease;
        }

        .banner.ok {
            background-color: var(--color-ok-bg);
            border: 1px solid var(--color-ok-border);
            color: #34d399;
            box-shadow: 0 0 15px rgba(16, 185, 129, 0.2);
        }

        .banner.atencao {
            background-color: var(--color-atencao-bg);
            border: 1px solid var(--color-atencao-border);
            color: #fbbf24;
            box-shadow: 0 0 15px rgba(245, 158, 11, 0.2);
        }

        .banner.critico {
            background-color: var(--color-critico-bg);
            border: 1px solid var(--color-critico-border);
            color: #f87171;
            box-shadow: 0 0 15px rgba(239, 68, 68, 0.2);
        }

        .banner.desconhecido {
            background-color: rgba(100, 116, 139, 0.15);
            border: 1px solid var(--color-desconhecido);
            color: #cbd5e1;
        }

        /* Grid System */
        .section-title {
            font-size: 1.1rem;
            font-weight: 600;
            color: var(--text-muted);
            margin-bottom: 1rem;
            text-transform: uppercase;
            letter-spacing: 0.05em;
        }

        .grid {
            display: grid;
            grid-template-columns: repeat(auto-fill, minmax(280px, 1fr));
            gap: 1.25rem;
            margin-bottom: 2rem;
        }

        /* Card Styles */
        .card {
            background-color: var(--bg-card);
            border: 1px solid var(--border-color);
            border-radius: 0.75rem;
            padding: 1.25rem;
            transition: transform 0.2s ease, border-color 0.2s ease;
            display: flex;
            flex-direction: column;
            justify-content: space-between;
        }

        .card:hover {
            transform: translateY(-2px);
            border-color: var(--bg-card-hover);
        }

        .card-header {
            display: flex;
            justify-content: space-between;
            align-items: flex-start;
            margin-bottom: 0.75rem;
        }

        .card-title {
            font-weight: 600;
            font-size: 1.05rem;
            display: flex;
            align-items: center;
            gap: 0.5rem;
        }

        .dot {
            width: 10px;
            height: 10px;
            border-radius: 50%;
            display: inline-block;
            flex-shrink: 0;
        }

        .dot.ok { background-color: var(--color-ok); box-shadow: 0 0 8px var(--color-ok); }
        .dot.problem { background-color: var(--color-critico); box-shadow: 0 0 8px var(--color-critico); }
        .dot.unknown { background-color: var(--color-desconhecido); }

        .badge {
            font-size: 0.75rem;
            font-weight: 700;
            padding: 0.2rem 0.5rem;
            border-radius: 0.375rem;
            text-transform: uppercase;
        }

        .badge.high { background-color: rgba(239, 68, 68, 0.2); color: #f87171; border: 1px solid rgba(239, 68, 68, 0.3); }
        .badge.medium { background-color: rgba(245, 158, 11, 0.2); color: #fbbf24; border: 1px solid rgba(245, 158, 11, 0.3); }
        .badge.low { background-color: rgba(59, 130, 246, 0.2); color: #60a5fa; border: 1px solid rgba(59, 130, 246, 0.3); }

        .card-body {
            font-size: 0.9rem;
            color: var(--text-muted);
        }

        .prob-text {
            color: #f87171;
            background-color: rgba(239, 68, 68, 0.1);
            padding: 0.5rem;
            border-radius: 0.375rem;
            margin-top: 0.5rem;
            font-size: 0.85rem;
            word-break: break-word;
        }

        .stat-value {
            font-size: 1.5rem;
            font-weight: 700;
            color: var(--text-main);
            margin: 0.25rem 0;
        }

        .stat-label {
            font-size: 0.8rem;
            color: var(--text-muted);
        }

        footer {
            text-align: center;
            color: var(--text-muted);
            font-size: 0.8rem;
            margin-top: 3rem;
            padding-top: 1rem;
            border-top: 1px solid var(--border-color);
        }
    </style>
</head>
<body>
    <div class="container">
        <header>
            <div class="brand">
                <span>🩺 homelab-watch</span>
                <span class="pulse-dot"></span>
            </div>
            <div class="freshness" id="freshness">Carregando...</div>
        </header>

        <div id="banner" class="banner desconhecido">
            <span>⚪ Carregando estado do homelab...</span>
        </div>

        <div class="section-title">Infraestrutura</div>
        <div class="grid" id="system-grid">
            <!-- Host e Backup Cards -->
        </div>

        <div class="section-title">Aplicações e Serviços</div>
        <div class="grid" id="apps-grid">
            <!-- Apps Cards -->
        </div>

        <footer>
            homelab-watch &bull; Read-Only Dashboard
        </footer>
    </div>

    <script>
        async function fetchEstado() {
            try {
                const res = await fetch('/api/estado', { cache: 'no-store' });
                if (!res.ok) throw new Error('Falha HTTP: ' + res.status);
                const data = await res.json();
                renderDashboard(data);
            } catch (err) {
                console.error('Erro ao buscar estado:', err);
                renderErro();
            }
        }

        function renderFreshness(ts) {
            const el = document.getElementById('freshness');
            if (!ts) {
                el.innerText = 'Sem dado de data/hora';
                return;
            }
            const agoraSec = Math.floor(Date.now() / 1000);
            const diff = Math.max(0, agoraSec - ts);
            if (diff < 60) {
                el.innerText = `atualizado há ${diff}s`;
            } else {
                const mins = Math.floor(diff / 60);
                el.innerText = `atualizado há ${mins}m ${diff % 60}s`;
            }
        }

        function renderDashboard(data) {
            renderFreshness(data.ts);

            // 1. Banner Status Geral
            const banner = document.getElementById('banner');
            const est = (data.estado_geral || '?').toLowerCase();
            banner.className = 'banner ' + (est === 'ok' ? 'ok' : est === 'atencao' ? 'atencao' : est === 'critico' ? 'critico' : 'desconhecido');
            
            if (est === 'ok') {
                banner.innerHTML = '<span>🟢 Tudo respirando no homelab</span>';
            } else if (est === 'atencao') {
                banner.innerHTML = '<span>🟡 Atenção</span>';
            } else if (est === 'critico') {
                banner.innerHTML = '<span>🔴 Crítico</span>';
            } else {
                banner.innerHTML = '<span>⚪ Estado Desconhecido ou Sem Dados</span>';
            }

            // 2. System Cards (Host & Backup)
            const sysGrid = document.getElementById('system-grid');
            let sysHtml = '';

            // Card Host
            const host = data.host || {};
            const hostOk = host.ok !== false;
            const load15 = host.load15 ?? 'N/A';
            const cores = host.cores ?? 'N/A';
            sysHtml += `
                <div class="card">
                    <div class="card-header">
                        <div class="card-title">
                            <span class="dot ${hostOk ? 'ok' : 'problem'}"></span>
                            HOST (Proxmox)
                        </div>
                        <span class="badge ${hostOk ? 'low' : 'high'}">${hostOk ? 'OK' : 'FALHA'}</span>
                    </div>
                    <div class="card-body">
                        <div class="stat-label">Load Average (15m) / Cores</div>
                        <div class="stat-value" style="color: ${hostOk ? 'var(--text-main)' : 'var(--color-critico)'}">
                            ${load15} <span style="font-size: 1rem; color: var(--text-muted);">/ ${cores} cores</span>
                        </div>
                    </div>
                </div>
            `;

            // Card Backup
            const backup = data.backup || {};
            const vzdumpTravado = backup.vzdump_travado === true;
            sysHtml += `
                <div class="card">
                    <div class="card-header">
                        <div class="card-title">
                            <span class="dot ${vzdumpTravado ? 'problem' : 'ok'}"></span>
                            BACKUP (vzdump)
                        </div>
                        <span class="badge ${vzdumpTravado ? 'high' : 'low'}">${vzdumpTravado ? 'TRAVADO' : 'OK'}</span>
                    </div>
                    <div class="card-body">
                        <div class="stat-label">Status do vzdump</div>
                        <div class="stat-value" style="color: ${vzdumpTravado ? 'var(--color-critico)' : 'var(--color-ok)'}">
                            ${vzdumpTravado ? '⚠️ TRAVADO' : '✅ ok'}
                        </div>
                    </div>
                </div>
            `;
            sysGrid.innerHTML = sysHtml;

            // 3. Apps Grid
            const appsGrid = document.getElementById('apps-grid');
            const apps = data.apps || [];
            if (apps.length === 0) {
                appsGrid.innerHTML = '<div style="color: var(--text-muted); grid-column: 1/-1;">Nenhuma aplicação registrada.</div>';
                return;
            }

            let appsHtml = '';
            apps.forEach(app => {
                const isOk = app.status === 'ok';
                const crit = (app.crit || 'low').toLowerCase();
                const prob = app.prob || '';

                appsHtml += `
                    <div class="card">
                        <div class="card-header">
                            <div class="card-title">
                                <span class="dot ${isOk ? 'ok' : 'problem'}"></span>
                                ${escapeHtml(app.nome || 'Sem Nome')}
                            </div>
                            <span class="badge ${crit}">${crit}</span>
                        </div>
                        <div class="card-body">
                            <div>Status: <strong style="color: ${isOk ? 'var(--color-ok)' : 'var(--color-critico)'}">${isOk ? 'ok' : 'problem'}</strong></div>
                            ${(!isOk && prob) ? `<div class="prob-text">${escapeHtml(prob)}</div>` : ''}
                        </div>
                    </div>
                `;
            });
            appsGrid.innerHTML = appsHtml;
        }

        function renderErro() {
            document.getElementById('freshness').innerText = 'Erro ao atualizar';
            const banner = document.getElementById('banner');
            banner.className = 'banner desconhecido';
            banner.innerHTML = '<span>⚠️ Não foi possível carregar o estado do homelab (/api/estado)</span>';
        }

        function escapeHtml(str) {
            return String(str)
                .replace(/&/g, "&amp;")
                .replace(/</g, "&lt;")
                .replace(/>/g, "&gt;")
                .replace(/"/g, "&quot;")
                .replace(/'/g, "&#039;");
        }

        // Executa imediatamente e agenda a cada 5s
        fetchEstado();
        setInterval(fetchEstado, 5000);
    </script>
</body>
</html>
"""

class PortalHandler(BaseHTTPRequestHandler):
    """Handler HTTP customizado para o Portal homelab-watch."""

    def log_message(self, format, *args):
        """Silencia os logs de requisições HTTP para evitar poluição no terminal/log."""
        pass

    def do_GET(self):
        """Trata requisições GET para '/' e '/api/estado'."""
        if self.path == "/" or self.path == "/index.html":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
            self.end_headers()
            self.wfile.write(HTML_TEMPLATE.encode("utf-8"))

        elif self.path == "/api/estado":
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
            self.end_headers()
            
            estado_data = self._ler_estado_json()
            self.wfile.write(json.dumps(estado_data).encode("utf-8"))

        else:
            self.send_response(404)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(b"404 Not Found")

    def _ler_estado_json(self):
        """Lê e valida o arquivo estado.json de forma segura (Read-Only)."""
        fallback = {"estado_geral": "?", "apps": []}
        if not os.path.exists(ESTADO_JSON_PATH):
            return fallback

        try:
            with open(ESTADO_JSON_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    return data
                return fallback
        except Exception:
            return fallback

def run():
    """Inicia o servidor HTTP."""
    server_address = (HOST, PORT)
    httpd = ThreadingHTTPServer(server_address, PortalHandler)
    print(f"🩺 homelab-watch Portal rodando em http://{HOST}:{PORT}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nServidor encerrado.")
        sys.exit(0)

if __name__ == "__main__":
    run()
