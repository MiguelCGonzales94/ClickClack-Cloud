import { baseDatosOffline } from "./baseDatos";

/**
 * Caché de lectura en IndexedDB. Permite que la agenda y el dispositivo autorizado estén disponibles
 * sin red: marcar no debe depender de haber podido consultar al servidor en ese momento.
 * La clave incluye el usuario para no mezclar datos si dos técnicos comparten el teléfono.
 */
export type ClaveCache = "agenda" | "dispositivos";

function clave(tipo: ClaveCache, usuarioId: number): string {
  return `${tipo}:${usuarioId}`;
}

export async function guardarCache<T>(tipo: ClaveCache, usuarioId: number, datos: T): Promise<void> {
  try {
    await baseDatosOffline.cache.put({
      clave: clave(tipo, usuarioId),
      datos,
      guardadoEn: new Date().toISOString(),
    });
  } catch {
    // La caché es una optimización: si IndexedDB falla (cuota, modo privado) la app sigue online.
  }
}

export async function leerCache<T>(
  tipo: ClaveCache,
  usuarioId: number,
): Promise<{ datos: T; guardadoEn: string } | null> {
  try {
    const entrada = await baseDatosOffline.cache.get(clave(tipo, usuarioId));
    return entrada ? { datos: entrada.datos as T, guardadoEn: entrada.guardadoEn } : null;
  } catch {
    return null;
  }
}
