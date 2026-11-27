import { onRequest } from "firebase-functions/v2/https";
import { defineSecret } from "firebase-functions/params";
import * as admin from "firebase-admin";
import * as crypto from "crypto";

admin.initializeApp();
const db = admin.firestore();

const madisaApiKeySecret = defineSecret("MADISA_API_KEY");

type DelegationCode = "BCN" | "PMI" | "IBZ" | "MAD" | "MAH";

const DELEGATION_ALIASES: Record<string, DelegationCode> = {
  BCN: "BCN",
  BARCELONA: "BCN",
  PMI: "PMI",
  PALMA: "PMI",
  "PALMA DE MALLORCA": "PMI",
  MALLORCA: "PMI",
  IBZ: "IBZ",
  IBIZA: "IBZ",
  EIVISSA: "IBZ",
  MAD: "MAD",
  MADRID: "MAD",
  MAH: "MAH",
  MENORCA: "MAH",
  MAHON: "MAH",
  MAHÓN: "MAH",
  MAO: "MAH",
  MAÓ: "MAH"
};

function normalizeDelegation(raw: unknown): DelegationCode | string {
  if (typeof raw !== "string") return "PMI";
  const cleaned = raw.trim().toUpperCase();
  if (!cleaned) return "PMI";
  return DELEGATION_ALIASES[cleaned] ?? cleaned;
}

function sanitizeDocId(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const cleaned = raw
    .trim()
    .replace(/[^a-zA-Z0-9._-]/g, "_")
    .replace(/^\.+$/, "");
  if (!cleaned || cleaned === "." || cleaned === ".." || cleaned.length > 128) {
    return null;
  }
  return cleaned;
}

function safeCompareSecret(provided: string, expected: string): boolean {
  const a = Buffer.from(provided, "utf8");
  const b = Buffer.from(expected, "utf8");
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function asCleanString(val: unknown, fallback = "", maxLen = 200): string {
  if (typeof val !== "string") return fallback;
  return val.replace(/[\u0000-\u001F\u007F]/g, " ").trim().slice(0, maxLen) || fallback;
}

function asFiniteNumber(val: unknown, fallback = 0): number {
  const n = typeof val === "number" ? val : Number(val);
  return Number.isFinite(n) ? n : fallback;
}

function sanitizeProcesses(raw: unknown, type: "ram" | "cpu"): Array<Record<string, unknown>> {
  if (!Array.isArray(raw)) return [];
  return raw.slice(0, 10).reduce<Array<Record<string, unknown>>>((acc, item) => {
    if (!item || typeof item !== "object" || Array.isArray(item)) return acc;
    const obj = item as Record<string, unknown>;
    const name = asCleanString(obj.name, "", 120);
    if (!name) return acc;
    if (type === "ram") {
      acc.push({ name, ram_mb: asFiniteNumber(obj.ram_mb, 0) });
    } else {
      acc.push({ name, cpu_seconds: asFiniteNumber(obj.cpu_seconds, 0) });
    }
    return acc;
  }, []);
}

function sanitizeLastShutdown(raw: unknown): Record<string, unknown> | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  const validCategories = new Set([
    "power_loss",
    "manual_user",
    "system_update",
    "software_planned",
    "clean_shutdown",
    "unknown"
  ]);
  const rawCategory = asCleanString(obj.category, "unknown", 40);
  const category = validCategories.has(rawCategory) ? rawCategory : "unknown";
  const eventId = obj.event_id === null || obj.event_id === undefined
    ? null
    : Math.trunc(asFiniteNumber(obj.event_id, 0));

  return {
    event_id: eventId,
    category,
    label: asCleanString(obj.label, "Sin registro reciente", 160),
    detail: asCleanString(obj.detail, "", 300),
    occurred_at: obj.occurred_at ? asCleanString(obj.occurred_at, "", 64) || null : null
  };
}

function sanitizeSystemMetrics(raw: unknown): Record<string, unknown> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const s = raw as Record<string, unknown>;
  return {
    ip_private: asCleanString(s.ip_private, "No disponible", 64),
    ip_public: asCleanString(s.ip_public, "No disponible", 64),
    cpu_usage_percent: asFiniteNumber(s.cpu_usage_percent, 0),
    ram_used_gb: asFiniteNumber(s.ram_used_gb, 0),
    ram_total_gb: asFiniteNumber(s.ram_total_gb, 0),
    ram_usage_percent: asFiniteNumber(s.ram_usage_percent, 0),
    disk_c_total_gb: asFiniteNumber(s.disk_c_total_gb, 0),
    disk_c_free_gb: asFiniteNumber(s.disk_c_free_gb, 0),
    disk_c_used_gb: asFiniteNumber(s.disk_c_used_gb, 0),
    disk_c_percent_free: asFiniteNumber(s.disk_c_percent_free, 0),
    sql_service_status: asCleanString(s.sql_service_status, "NotInstalled", 40),
    print_spooler_jobs: Math.max(0, Math.trunc(asFiniteNumber(s.print_spooler_jobs, 0))),
    uptime_hours: asFiniteNumber(s.uptime_hours, 0),
    uptime_human: asCleanString(s.uptime_human, "Desconocido", 80),
    uptime_formatted: asCleanString(s.uptime_formatted, "0:00:00:00", 40),
    last_shutdown: sanitizeLastShutdown(s.last_shutdown),
    top_ram_processes: sanitizeProcesses(s.top_ram_processes, "ram"),
    top_cpu_processes: sanitizeProcesses(s.top_cpu_processes, "cpu")
  };
}

function sanitizeDatabaseMetrics(raw: unknown): Record<string, unknown> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const d = raw as Record<string, unknown>;
  const out: Record<string, unknown> = {};
  if (typeof d.connected === "boolean") out.connected = d.connected;
  if (d.last_trans_datetime !== undefined) {
    const cleanDt = asCleanString(d.last_trans_datetime, "", 64);
    if (cleanDt) out.last_trans_datetime = cleanDt;
  }
  if (d.blocked_processes !== undefined) {
    out.blocked_processes = Math.max(0, Math.trunc(asFiniteNumber(d.blocked_processes, 0)));
  }
  return out;
}

interface ChangeEntry {
  timestamp: string;
  field: string;
  summary: string;
  from?: string;
  to?: string;
}

function detectDocChanges(
  prev: Record<string, any> | undefined,
  nextData: {
    client_id: string;
    client_name: string;
    terminal_id: string;
    delegation: string;
    system: Record<string, any>;
    timestamp: string;
  }
): ChangeEntry[] {
  if (!prev) {
    return [
      {
        timestamp: nextData.timestamp,
        field: "register",
        summary: "Equipo registrado en plataforma v2"
      }
    ];
  }

  const changes: ChangeEntry[] = [];
  const prevTerminal = asCleanString(prev.terminal_id);
  if (prevTerminal && prevTerminal !== nextData.terminal_id) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "terminal_id",
      summary: `Hostname: ${prevTerminal} -> ${nextData.terminal_id}`,
      from: prevTerminal,
      to: nextData.terminal_id
    });
  }

  const prevClientName = asCleanString(prev.client_name);
  if (prevClientName && prevClientName !== nextData.client_name) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "client_name",
      summary: `Nombre interno: ${prevClientName} -> ${nextData.client_name}`,
      from: prevClientName,
      to: nextData.client_name
    });
  }

  const prevDelegation = String(normalizeDelegation(prev.delegation));
  if (prev.delegation && prevDelegation !== nextData.delegation) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "delegation",
      summary: `Delegación: ${prevDelegation} -> ${nextData.delegation}`,
      from: prevDelegation,
      to: nextData.delegation
    });
  }

  const prevSql = asCleanString(prev.system?.sql_service_status);
  const nextSql = asCleanString(nextData.system?.sql_service_status);
  if (prevSql && nextSql && prevSql !== nextSql) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "sql_service_status",
      summary: `SQL Server: ${prevSql} -> ${nextSql}`,
      from: prevSql,
      to: nextSql
    });
  }

  const prevShutdownTime = asCleanString(prev.system?.last_shutdown?.occurred_at);
  const nextShutdownTime = asCleanString(nextData.system?.last_shutdown?.occurred_at);
  const nextShutdownLabel = asCleanString(nextData.system?.last_shutdown?.label);
  if (nextShutdownTime && nextShutdownTime !== prevShutdownTime && nextShutdownLabel) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "last_shutdown",
      summary: `Último apagado: ${nextShutdownLabel}`,
      to: nextShutdownLabel
    });
  }

  const prevIp = asCleanString(prev.system?.ip_public);
  const nextIp = asCleanString(nextData.system?.ip_public);
  if (prevIp && nextIp && prevIp !== nextIp) {
    changes.push({
      timestamp: nextData.timestamp,
      field: "ip_public",
      summary: `IP pública: ${prevIp} -> ${nextIp}`,
      from: prevIp,
      to: nextIp
    });
  }

  return changes;
}

export const reportTelemetry = onRequest(
  { secrets: [madisaApiKeySecret] },
  async (req, res) => {
    if (req.method !== "POST") {
      res.status(405).send({ error: "Método no permitido" });
      return;
    }

    const expectedKey = madisaApiKeySecret.value() || process.env.MADISA_API_KEY || "";
    if (!expectedKey) {
      console.error("MADISA_API_KEY no está configurada en Secret Manager / entorno.");
      res.status(503).send({ error: "Servicio de ingesta no configurado" });
      return;
    }

    const rawHeader = req.headers["x-madisa-key"];
    const clientKey = Array.isArray(rawHeader) ? rawHeader[0] : rawHeader;
    if (!clientKey || !safeCompareSecret(clientKey, expectedKey)) {
      res.status(401).send({ error: "No autorizado" });
      return;
    }

    try {
      const payload = req.body;

      if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
        res.status(400).send({ error: "Payload JSON inválido" });
        return;
      }

      const clientId = asCleanString(payload.client_id, "", 80);
      const terminalId = asCleanString(payload.terminal_id, "", 80);
      if (!clientId || !terminalId) {
        res.status(400).send({ error: "Faltan campos obligatorios: client_id o terminal_id" });
        return;
      }

      const deviceId = sanitizeDocId(payload.device_id);
      const fallbackId = sanitizeDocId(`${clientId}_${terminalId}`.toUpperCase());
      const docId = deviceId || fallbackId;
      if (!docId) {
        res.status(400).send({ error: "No se pudo determinar un identificador válido de documento" });
        return;
      }

      const delegation = normalizeDelegation(payload.delegation);
      const clientName = asCleanString(payload.client_name, "Cliente Sin Nombre", 120);
      const reportTimestamp = asCleanString(payload.timestamp, new Date().toISOString(), 64);
      const zoneValue = asFiniteNumber(payload.zone, 1);
      const systemObj = sanitizeSystemMetrics(payload.system);
      const databaseObj = sanitizeDatabaseMetrics(payload.database);

      const docRef = db.collection("terminals").doc(docId);
      const prevSnap = await docRef.get();
      let prevData = prevSnap.exists ? prevSnap.data() : undefined;

      // Comprobar si existe documento heredado CLIENT_HOSTNAME para consolidar sin pérdida de datos
      const legacyDocId = sanitizeDocId(payload.legacy_doc_id);
      let legacyRefToDelete: admin.firestore.DocumentReference | null = null;
      let legacyData: Record<string, any> | undefined;

      if (legacyDocId && legacyDocId !== docId) {
        const legacyRef = db.collection("terminals").doc(legacyDocId);
        const legacySnap = await legacyRef.get();
        if (legacySnap.exists) {
          const candidateData = legacySnap.data();
          const legacyDeviceId = sanitizeDocId(candidateData?.device_id);
          if (!legacyDeviceId || legacyDeviceId === docId) {
            legacyRefToDelete = legacyRef;
            legacyData = candidateData;
            if (!prevData) {
              prevData = candidateData;
            }
          }
        }
      }

      const newChanges = detectDocChanges(prevData, {
        client_id: clientId,
        client_name: clientName,
        terminal_id: terminalId,
        delegation: String(delegation),
        system: systemObj,
        timestamp: reportTimestamp
      });

      const prevHistory: ChangeEntry[] = Array.isArray(prevData?.last_changes)
        ? prevData.last_changes
        : Array.isArray(legacyData?.last_changes)
          ? legacyData.last_changes
          : [];
      const mergedChanges = [...newChanges, ...prevHistory].slice(0, 10);

      const finalDatabaseObj =
        Object.keys(databaseObj).length > 0
          ? databaseObj
          : legacyData?.database && typeof legacyData.database === "object"
            ? sanitizeDatabaseMetrics(legacyData.database)
            : {};

      await docRef.set(
        {
          device_id: deviceId || docId,
          machine_guid: asCleanString(payload.machine_guid, "", 80) || null,
          client_id: clientId,
          client_name: clientName,
          delegation,
          zone: zoneValue,
          terminal_id: terminalId,
          agent_version: asCleanString(payload.agent_version, "2.0.0", 24),
          timestamp: reportTimestamp,
          last_seen: admin.firestore.FieldValue.serverTimestamp(),
          server_timestamp: admin.firestore.FieldValue.serverTimestamp(),
          last_changes: mergedChanges,
          system: systemObj,
          database: finalDatabaseObj
        },
        { merge: true }
      );

      if (legacyRefToDelete) {
        await legacyRefToDelete.delete();
      }

      res.status(200).send({ status: "ok", docId });
    } catch (error) {
      console.error("Error guardando telemetría:", error);
      res.status(500).send({ error: "Error interno al guardar la telemetría" });
    }
  }
);
