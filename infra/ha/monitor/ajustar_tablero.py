"""Ajusta un tablero guardado desde Grafana SIN cambiar su disposición.

Uso:  python ajustar_tablero.py <entrada.json> <salida.json>

- Memoria por contenedor: un panel por nodo («Nodo 01», «Nodo 02»), nombres cortos («backend») y color
  según el LÍMITE de cada contenedor (verde, naranja desde el 75 %, rojo desde el 90 %).
- Paneles de estado: solo el valor actual, para no mostrar el rol viejo de un nodo apagado.
"""
import copy
import json
import sys

# Límites de memoria en MiB, los de los archivos Compose (comprobados con cAdvisor).
LIMITES = {"backend": 900, "postgres": 640, "etcd": 256, "proxy": 128, "cadvisor": 256,
           "frontend-admin": 64, "frontend-campo": 64, "node-exporter": 64, "postgres-exporter": 64}

# «clickclak-exportadores-cadvisor-1» -> «cadvisor»
NODOS = (("nodo1", "Nodo 01"), ("nodo2", "Nodo 02"))


def consulta(nodo):
    return ('label_replace(container_memory_working_set_bytes{job="contenedores",nodo="%s",name=~"clickclak.*"} '
            '/ 1024 / 1024, "contenedor", "$1", "name", "clickclak-(?:etcd-|exportadores-)?(.+)-1")' % nodo)


def es_memoria(panel):
    return any("container_memory_working_set_bytes" in t.get("expr", "") for t in panel.get("targets") or [])


entrada, salida = sys.argv[1], sys.argv[2]
tablero = json.load(open(entrada, encoding="utf-8"))

# La primera vez hay un solo panel con los dos nodos: se parte en dos, lado a lado, en el mismo espacio.
memorias = [p for p in tablero["panels"] if es_memoria(p)]
if len(memorias) == 1:
    original = memorias[0]
    g = original["gridPos"]
    mitad = (g["w"] + 1) // 2
    segundo = copy.deepcopy(original)
    segundo["id"] = max(p["id"] for p in tablero["panels"]) + 1
    original["gridPos"] = {**g, "w": mitad}
    segundo["gridPos"] = {**g, "x": g["x"] + mitad, "w": g["w"] - mitad}
    tablero["panels"].insert(tablero["panels"].index(original) + 1, segundo)
    memorias = [original, segundo]
    for panel, (nodo, _) in zip(memorias, NODOS):
        panel["targets"][0]["expr"] = consulta(nodo)

memoria = estados = 0
for panel in tablero["panels"]:
    objetivos = panel.get("targets") or []
    if es_memoria(panel):
        nodo, titulo = next(n for n in NODOS if f'nodo="{n[0]}"' in objetivos[0]["expr"])
        panel["title"] = f"{titulo} - Memoria RAM por contenedor (MiB)"
        # Solo el valor actual: un contenedor recreado no debe salir dos veces.
        objetivos[0].update({"expr": consulta(nodo), "legendFormat": "{{contenedor}}", "instant": True, "range": False})
        campos = panel.setdefault("fieldConfig", {})
        base = campos.setdefault("defaults", {})
        base.update({"unit": "mbytes", "min": 0, "color": {"mode": "thresholds"},
                     "thresholds": {"mode": "percentage", "steps": [{"color": "green", "value": None},
                                                                    {"color": "orange", "value": 75},
                                                                    {"color": "red", "value": 90}]}})
        base.pop("max", None)
        campos["overrides"] = [{"matcher": {"id": "byRegexp", "options": f"/^{nombre}$/"},
                                "properties": [{"id": "max", "value": limite}]}
                               for nombre, limite in LIMITES.items()]
        memoria += 1
    elif panel.get("type") == "stat":
        for t in objetivos:
            t.update({"instant": True, "range": False})
        estados += 1

if not memoria:
    sys.exit("No hay ningún panel de memoria por contenedor en ese archivo: guarda el JSON actual desde Grafana.")
with open(salida, "w", encoding="utf-8", newline="\n") as f:
    json.dump(tablero, f, indent=2, ensure_ascii=False)
    f.write("\n")
print(f"paneles: {len(tablero['panels'])}; memoria ajustada: {memoria}; estados con valor actual: {estados}")
