import type { ErrorApi } from "../types/api";

const URL_BASE = import.meta.env.VITE_API_URL ?? "";

/**
 * Con "una barra de señal" fetch puede quedarse colgado minutos sin fallar. Pasado este tiempo se
 * aborta (AbortError, no es ErrorHttp → se trata como reintentable) para que la marcación pase a la
 * cola local en vez de dejar la pantalla en "Registrando…".
 */
const TIMEOUT_MS = 15000;

export class ErrorHttp extends Error {
  constructor(
    public readonly status: number,
    mensaje: string,
  ) {
    super(mensaje);
  }
}

interface OpcionesSolicitud {
  token?: string | null;
  cuerpo?: unknown;
}

async function solicitar<T>(
  metodo: "GET" | "POST",
  ruta: string,
  { token, cuerpo }: OpcionesSolicitud = {},
): Promise<T> {
  const cabeceras: Record<string, string> = {};
  if (cuerpo !== undefined) {
    cabeceras["Content-Type"] = "application/json";
  }
  if (token) {
    cabeceras["Authorization"] = `Bearer ${token}`;
  }

  const controlador = new AbortController();
  const temporizador = window.setTimeout(() => controlador.abort(), TIMEOUT_MS);
  let respuesta: Response;
  try {
    respuesta = await fetch(`${URL_BASE}${ruta}`, {
      method: metodo,
      headers: cabeceras,
      body: cuerpo !== undefined ? JSON.stringify(cuerpo) : undefined,
      signal: controlador.signal,
    });
  } finally {
    window.clearTimeout(temporizador);
  }

  if (!respuesta.ok) {
    let mensaje = `Error de red (${respuesta.status})`;
    try {
      const cuerpoError = (await respuesta.json()) as ErrorApi;
      mensaje = cuerpoError.error ?? mensaje;
    } catch {
      // El backend siempre responde JSON en sus errores; si no pudo parsearse
      // se conserva el mensaje genérico anterior.
    }
    throw new ErrorHttp(respuesta.status, mensaje);
  }

  if (respuesta.status === 204) {
    return undefined as T;
  }
  return (await respuesta.json()) as T;
}

export const clienteApi = {
  get: <T>(ruta: string, token?: string | null) => solicitar<T>("GET", ruta, { token }),
  post: <T>(ruta: string, cuerpo: unknown, token?: string | null) =>
    solicitar<T>("POST", ruta, { token, cuerpo }),
};
