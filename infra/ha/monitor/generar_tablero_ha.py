"""Genera el tablero del failover (dashboards/failover.json).

Uso:  python infra/ha/monitor/generar_tablero_ha.py
"""
import json
import pathlib

DS = {"type": "prometheus", "uid": "prometheus"}
paneles = []


def _panel(titulo, tipo, x, y, w, h, exprs=()):
    p = {"id": len(paneles) + 1, "type": tipo, "title": titulo, "gridPos": {"x": x, "y": y, "w": w, "h": h}}
    if exprs:
        p["datasource"] = DS
        p["targets"] = [{"refId": chr(65 + i), "expr": e, "legendFormat": l, "datasource": DS}
                        for i, (e, l) in enumerate(exprs)]
    paneles.append(p)
    return p


def estado(titulo, expr, textos, x, y, w=4, h=4):
    """Panel de un valor; textos = {valor: (texto, color)}."""
    p = _panel(titulo, "stat", x, y, w, h, [(expr, "{{nodo}}")])
    # Solo el valor de AHORA: con un rango, el panel mostraba el último dato de un nodo ya apagado
    # (parecía haber dos primarias).
    p["targets"][0].update({"instant": True, "range": False})
    p["fieldConfig"] = {"defaults": {
        "mappings": [{"type": "value", "options": {str(v): {"text": t, "color": c} for v, (t, c) in textos.items()}}],
        "noValue": "SIN DATOS", "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": None}]},
        "color": {"mode": "thresholds"}}, "overrides": []}
    p["options"] = {"colorMode": "background", "graphMode": "none", "textMode": "value_and_name"}


def serie(titulo, exprs, x, y, w=12, h=7, unidad=None, maximo=None):
    p = _panel(titulo, "timeseries", x, y, w, h, exprs)
    p["fieldConfig"] = {"defaults": {"custom": {"lineWidth": 2, "fillOpacity": 10, "lineInterpolation": "stepAfter"}},
                        "overrides": []}
    if unidad:
        p["fieldConfig"]["defaults"]["unit"] = unidad
    if maximo is not None:
        p["fieldConfig"]["defaults"].update({"min": 0, "max": maximo})
    p["options"] = {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}


# Un nodo que no responde no muestra su último rol, sino "SIN DATOS".
VIVO = 'and on(instance) (up{job="patroni"} == 1)'
ARRIBA = {0: ("CAÍDO", "red"), 1: ("ARRIBA", "green")}
ROL = {0: ("RÉPLICA", "blue"), 1: ("PRIMARIA", "green")}

# Disposición acordada: CPU y memoria arriba; debajo los estados (izquierda) y las alertas (derecha).
# En el laboratorio local no hay node_exporter ni cAdvisor: esos tres paneles salen sin datos.
serie("CPU (%)", [('100 - avg by (nodo) (rate(node_cpu_seconds_total{mode="idle"}[1m])) * 100', "{{nodo}}")],
      0, 0, h=8, unidad="percent", maximo=100)
serie("Memoria RAM usada (%)",
      [('(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100', "{{nodo}}")],
      12, 0, h=8, unidad="percent", maximo=100)
estado("Backend", 'up{job="backend"}', ARRIBA, 0, 8, 12)
estado("etcd (quórum: 2 de 3)", 'up{job="etcd"}', ARRIBA, 0, 12, 12)
for i, n in enumerate(("nodo1", "nodo2")):
    x = i * 6
    estado(f"{n}: rol", f'patroni_primary{{nodo="{n}"}} {VIVO}', ROL, x, 16, 6)
    estado(f"{n}: Patroni", f'up{{job="patroni",nodo="{n}"}}', ARRIBA, x, 20, 6)
    estado(f"{n}: en el balanceador", f'probe_success{{job="sonda-nodos",nodo="{n}"}}', ARRIBA, x, 24, 6)
alertas = _panel("Alertas activas", "alertlist", 12, 8, 12, 20)
alertas["options"] = {"maxItems": 20, "sortOrder": 1, "viewMode": "list", "groupMode": "default",
                      "stateFilter": {"firing": True, "pending": True, "noData": False, "normal": False, "error": True},
                      "datasource": "Prometheus"}
serie("Memoria RAM por contenedor (MiB)",
      [('container_memory_working_set_bytes{job="contenedores",name=~"clickclak.*"} / 1024 / 1024', "{{nodo}} {{name}}")],
      0, 28, w=24, h=10, unidad="mbytes")

tablero = {"uid": "failover", "title": "ClickClak: failover automático", "timezone": "browser",
           "schemaVersion": 39, "refresh": "5s", "time": {"from": "now-15m", "to": "now"}, "panels": paneles}
destino = pathlib.Path(__file__).parent / "dashboards" / "failover.json"
destino.parent.mkdir(exist_ok=True)
destino.write_text(json.dumps(tablero, indent=2, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")
print(f"{destino.name}: {len(paneles)} paneles")
