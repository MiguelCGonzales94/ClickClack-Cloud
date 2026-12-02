import Dexie, { type Table } from "dexie";
import type { RespuestaMarcacion, SolicitudRegistrarMarcacion } from "../types/api";

export type EstadoMarcacionOffline = "PENDIENTE" | "SINCRONIZANDO" | "SINCRONIZADA" | "ERROR";

export interface MarcacionOffline {
  id?: number;
  uuidCliente: string;
  usuarioId: number;
  solicitud: SolicitudRegistrarMarcacion;
  estado: EstadoMarcacionOffline;
  intentos: number;
  creadaEn: string;
  actualizadaEn: string;
  sincronizadaEn?: string;
  ultimoError?: string;
  respuesta?: RespuestaMarcacion;
}

/** Copia local de datos de solo lectura (agenda, dispositivos) para poder operar sin red. */
export interface EntradaCache {
  clave: string;
  datos: unknown;
  guardadoEn: string;
}

class BaseDatosClickClakCampo extends Dexie {
  marcaciones!: Table<MarcacionOffline, number>;
  cache!: Table<EntradaCache, string>;

  constructor() {
    super("clickclak-campo");
    this.version(1).stores({
      marcaciones: "++id,&uuidCliente,usuarioId,estado,creadaEn",
    });
    // v2: se conserva la tabla de marcaciones tal cual y se agrega la caché.
    this.version(2).stores({
      marcaciones: "++id,&uuidCliente,usuarioId,estado,creadaEn",
      cache: "clave",
    });
  }
}

export const baseDatosOffline = new BaseDatosClickClakCampo();
