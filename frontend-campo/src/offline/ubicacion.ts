/**
 * Captura de ubicación pensada para operar sin datos móviles.
 *
 * - El GPS del teléfono NO necesita internet. Lo que sí tarda es el "arranque en frío" (varios
 *   segundos, más en interiores), por eso el primer intento da más margen que antes (12 s → 20 s).
 * - Si el GPS no responde, se cae a la ubicación aproximada (celdas/Wi-Fi) o a una posición reciente
 *   (hasta 5 min). Esa posición es menos precisa, pero se envía junto con `precisionMetros` para que
 *   el backend la evalúe con sus controles de coherencia (distancia, precisión).
 * - Un permiso denegado no se reintenta: no tiene sentido.
 */
export type ErrorUbicacion = "PERMISO_DENEGADO" | "NO_DISPONIBLE" | "TIEMPO_AGOTADO";

export class ErrorUbicacionNavegador extends Error {
  constructor(public readonly tipo: ErrorUbicacion) {
    super(tipo);
  }
}

function pedir(opciones: PositionOptions): Promise<GeolocationPosition> {
  return new Promise((resolver, rechazar) =>
    navigator.geolocation.getCurrentPosition(resolver, rechazar, opciones),
  );
}

function aTipo(error: GeolocationPositionError): ErrorUbicacion {
  if (error.code === error.PERMISSION_DENIED) return "PERMISO_DENEGADO";
  if (error.code === error.TIMEOUT) return "TIEMPO_AGOTADO";
  return "NO_DISPONIBLE";
}

export async function capturarUbicacion(): Promise<GeolocationPosition> {
  try {
    return await pedir({ enableHighAccuracy: true, timeout: 20000, maximumAge: 0 });
  } catch (primero) {
    const errorGps = primero as GeolocationPositionError;
    if (errorGps.code === errorGps.PERMISSION_DENIED) {
      throw new ErrorUbicacionNavegador("PERMISO_DENEGADO");
    }
    try {
      return await pedir({ enableHighAccuracy: false, timeout: 10000, maximumAge: 5 * 60 * 1000 });
    } catch (segundo) {
      throw new ErrorUbicacionNavegador(aTipo(segundo as GeolocationPositionError));
    }
  }
}

export function mensajeErrorUbicacion(error: unknown): string {
  const tipo = error instanceof ErrorUbicacionNavegador ? error.tipo : "NO_DISPONIBLE";
  switch (tipo) {
    case "PERMISO_DENEGADO":
      return "No hay permiso de ubicación. Actívalo en los ajustes del sitio (Chrome → Ubicación) y vuelve a intentar.";
    case "TIEMPO_AGOTADO":
      return "El GPS no respondió a tiempo. Sal a un lugar con vista al cielo, confirma que la ubicación del teléfono está activada y vuelve a intentar.";
    default:
      return "No se pudo obtener la ubicación. Activa la ubicación del teléfono (GPS) y vuelve a intentar.";
  }
}
