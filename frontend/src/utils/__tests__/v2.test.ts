import test from 'node:test';
import assert from 'node:assert/strict';

import { normalizeDelegation, getDelegationLabel, DELEGATION_FILTER_OPTIONS } from '../delegations';
import {
  applyTerminalEvaluation,
  evaluateStatus,
  fixMojibake,
  formatShutdownDetail,
  hasGlobalClientClockSkew,
  normalizeLastShutdown,
  parseTimestampMs
} from '../telemetryEvaluation';
import { buildRecentReportEntries, detectSessionChanges } from '../recentActivity';
import { buildConsolidatedPrimaryPatch, findDuplicateGroups } from '../deduplication';
import { getDefaultRoleForUid, INITIAL_AUTH_DIRECTORY, isInitialAdminUid } from '../userManagement';
import {
  groupTerminalsByExactClient,
  isExactClientMatch,
  normalizeExactClientKey
} from '../clientGrouping';
import type { ChangeLogEntry, TerminalTelemetry } from '../../types/telemetry';

test('delegations: normalizes short codes and legacy names including Menorca (MAH)', () => {
  assert.deepEqual(DELEGATION_FILTER_OPTIONS, ['TODAS', 'BCN', 'PMI', 'IBZ', 'MAD', 'MAH']);
  assert.equal(normalizeDelegation('BARCELONA'), 'BCN');
  assert.equal(normalizeDelegation(' barcelona '), 'BCN');
  assert.equal(normalizeDelegation('PALMA'), 'PMI');
  assert.equal(normalizeDelegation('Palma de Mallorca'), 'PMI');
  assert.equal(normalizeDelegation('IBIZA'), 'IBZ');
  assert.equal(normalizeDelegation('MADRID'), 'MAD');
  assert.equal(normalizeDelegation('MENORCA'), 'MAH');
  assert.equal(normalizeDelegation('Mahón'), 'MAH');
  assert.equal(normalizeDelegation('mah'), 'MAH');
  assert.equal(normalizeDelegation(''), 'PMI');
  assert.equal(normalizeDelegation(null), 'PMI');
  assert.equal(normalizeDelegation('VALENCIA'), 'VALENCIA');
  assert.equal(getDelegationLabel('MENORCA'), 'Menorca');
  assert.equal(getDelegationLabel('PMI'), 'Palma');
});

test('telemetryEvaluation: evaluates offline, clock skew, disk, CPU, SQL and legacy timestamps', () => {
  const now = Date.UTC(2026, 10, 27, 20, 0, 0);
  const recentIso = new Date(now - 3 * 60 * 1000).toISOString();
  const staleIso = new Date(now - 20 * 60 * 1000).toISOString();

  assert.equal(parseTimestampMs({ toMillis: () => 123456 }), 123456);
  assert.equal(parseTimestampMs({ seconds: 100 }), 100000);
  assert.equal(parseTimestampMs('invalid-date'), null);

  const ok = evaluateStatus(
    { cpu_usage_percent: 25, disk_c_percent_free: 40, sql_service_status: 'Running' },
    recentIso,
    now
  );
  assert.equal(ok.status, 'green');
  assert.equal(ok.isOffline, false);

  const offline = evaluateStatus(
    { cpu_usage_percent: 10, disk_c_percent_free: 60, sql_service_status: 'Running' },
    staleIso,
    now
  );
  assert.equal(offline.status, 'red');
  assert.equal(offline.isOffline, true);

  const sqlDown = evaluateStatus(
    { cpu_usage_percent: 10, disk_c_percent_free: 60, sql_service_status: 'Stopped' },
    recentIso,
    now
  );
  assert.equal(sqlDown.status, 'red');
  assert.equal(sqlDown.isOffline, false);

  const lowDiskAmber = evaluateStatus(
    { cpu_usage_percent: 10, disk_c_percent_free: 12, sql_service_status: 'Running' },
    recentIso,
    now
  );
  assert.equal(lowDiskAmber.status, 'amber');

  const evaluated = applyTerminalEvaluation(
    {
      id: 'DEV-1',
      client_id: 'C1',
      client_name: 'Bar Sol',
      delegation: 'MENORCA',
      terminal_id: 'TPV1',
      timestamp: new Date(now + 25 * 60 * 1000).toISOString(),
      system: {
        cpu_usage_percent: 20,
        ram_used_gb: 4,
        ram_total_gb: 8,
        disk_c_percent_free: 50,
        sql_service_status: 'NotInstalled'
      }
    },
    now
  );
  assert.equal(evaluated.delegation, 'MAH');
  assert.equal(evaluated.hasClockSkew, true);
  assert.equal(evaluated.status, 'green');

  assert.equal(
    hasGlobalClientClockSkew([
      { ...evaluated, isOffline: true, timestamp: staleIso },
      { ...evaluated, id: 'DEV-2', isOffline: true, timestamp: staleIso }
    ]),
    true
  );
});

test('recentActivity: detects hostname/name/status changes and slices 10/25/50 sorted newest first', () => {
  const base: TerminalTelemetry = {
    id: 'DEV-1',
    device_id: 'DEV-1',
    client_id: 'CLI-1',
    client_name: 'Cafeteria Centro',
    delegation: 'PMI',
    terminal_id: 'OLD-PC',
    status: 'green',
    isOffline: false,
    hasClockSkew: false,
    timestamp: '2026-11-27T19:00:00Z',
    system: {
      cpu_usage_percent: 15,
      ram_used_gb: 4,
      ram_total_gb: 8,
      disk_c_percent_free: 50,
      sql_service_status: 'Running'
    }
  };

  const next: TerminalTelemetry = {
    ...base,
    terminal_id: 'NEW-TPV',
    client_name: 'Cafeteria Norte',
    delegation: 'MAH',
    status: 'red',
    isOffline: true,
    hasClockSkew: true,
    timestamp: '2026-11-27T19:05:00Z',
    system: {
      ...base.system,
      sql_service_status: 'Stopped'
    }
  };

  const diffs = detectSessionChanges(base, next, '2026-11-27T19:05:00Z');
  const fields = diffs.map((d) => d.field);
  assert.equal(diffs.length, 6);
  assert.ok(fields.includes('terminal_id'));
  assert.ok(fields.includes('client_name'));
  assert.ok(fields.includes('delegation'));
  assert.ok(fields.includes('status'));
  assert.ok(fields.includes('clock_skew'));
  assert.ok(fields.includes('sql_service_status'));

  const list: TerminalTelemetry[] = Array.from({ length: 60 }, (_, idx) => ({
    ...base,
    id: `DEV-${idx}`,
    device_id: `DEV-${idx}`,
    terminal_id: `TPV-${idx}`,
    timestamp: new Date(Date.UTC(2026, 10, 27, 10, idx, 0)).toISOString()
  }));

  const changesMap = new Map<string, ChangeLogEntry[]>([['DEV-59', diffs]]);
  const top10 = buildRecentReportEntries(list, 10, changesMap);
  const top25 = buildRecentReportEntries(list, 25, changesMap);
  const top50 = buildRecentReportEntries(list, 50, changesMap);

  assert.equal(top10.length, 10);
  assert.equal(top25.length, 25);
  assert.equal(top50.length, 50);
  assert.equal(top10[0]?.terminal.id, 'DEV-59');
  assert.equal(top10[9]?.terminal.id, 'DEV-50');
  assert.equal(top10[0]?.changes.length, 5);
});

test('deduplication: detects legacy v1 + v2 duplicates and hostname-change duplicates without false positives', () => {
  const terminals: TerminalTelemetry[] = [
    // Grupo 1: v1 legacy + v2 device_id mismo cliente/hostname
    {
      id: 'CLI1_TPV1',
      client_id: 'CLI1',
      client_name: 'Restaurante Mar',
      delegation: 'PALMA',
      terminal_id: 'TPV1',
      timestamp: '2026-11-27T10:00:00Z',
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.1.50' }
    },
    {
      id: 'DEV-AAA',
      device_id: 'DEV-AAA',
      agent_version: '2.0.0',
      client_id: 'CLI1',
      client_name: 'Restaurante Mar',
      delegation: 'PMI',
      terminal_id: 'TPV1',
      timestamp: '2026-11-27T11:00:00Z',
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.1.50' }
    },
    // Grupo 2: cambio de hostname con misma IP privada y cliente
    {
      id: 'CLI2_OLDHOST',
      client_id: 'CLI2',
      client_name: 'Tienda Ibiza',
      delegation: 'IBZ',
      terminal_id: 'OLDHOST',
      timestamp: '2026-11-26T10:00:00Z',
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.2.20' }
    },
    {
      id: 'DEV-BBB',
      device_id: 'DEV-BBB',
      agent_version: '2.0.0',
      client_id: 'CLI2',
      client_name: 'Tienda Ibiza Renovada',
      delegation: 'IBZ',
      terminal_id: 'NEWHOST',
      timestamp: '2026-11-27T12:00:00Z',
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.2.20' }
    },
    // Equipo único válido (mismo cliente, distinto TPV e IP distinta -> NO debe marcarse duplicado)
    {
      id: 'DEV-CCC',
      device_id: 'DEV-CCC',
      agent_version: '2.0.0',
      client_id: 'CLI2',
      client_name: 'Tienda Ibiza Caja 2',
      delegation: 'IBZ',
      terminal_id: 'TPV-CAJA2',
      timestamp: '2026-11-27T12:00:00Z',
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.2.21' }
    }
  ];

  const groups = findDuplicateGroups(terminals);
  assert.equal(groups.length, 2);
  assert.equal(groups[0]?.primary.id, 'DEV-AAA');
  assert.equal(groups[0]?.duplicates[0]?.id, 'CLI1_TPV1');
  assert.equal(groups[1]?.primary.id, 'DEV-BBB');
  assert.equal(groups[1]?.duplicates[0]?.id, 'CLI2_OLDHOST');
});

test('v2 regressions: server_timestamp goes offline after 15m, change deduplication, multi-TPV store and lossless consolidation', () => {
  const now = Date.UTC(2026, 10, 27, 20, 0, 0);
  const twentyMinAgo = new Date(now - 20 * 60 * 1000).toISOString();
  const twoMinAgo = new Date(now - 2 * 60 * 1000).toISOString();

  // 1. Terminal con server_timestamp antiguo (>15 min) DEBE marcarse Offline aunque timestamp == server_timestamp
  const staleServerTerminal = applyTerminalEvaluation(
    {
      id: 'DEV-STALE',
      device_id: 'DEV-STALE',
      client_id: 'C-STALE',
      client_name: 'Bar Tarde',
      delegation: 'BCN',
      terminal_id: 'TPV-1',
      timestamp: twentyMinAgo,
      server_timestamp: twentyMinAgo,
      system: {
        cpu_usage_percent: 10,
        ram_used_gb: 2,
        ram_total_gb: 8,
        disk_c_percent_free: 50,
        sql_service_status: 'Running'
      }
    },
    now
  );
  assert.equal(staleServerTerminal.isOffline, true);
  assert.equal(staleServerTerminal.status, 'red');
  assert.equal(staleServerTerminal.hasClockSkew, false);

  // 2. Terminal online con reloj local adelantado respecto a server_timestamp: NO Offline pero SÍ hasClockSkew
  const skewedOnlineTerminal = applyTerminalEvaluation(
    {
      id: 'DEV-SKEW',
      device_id: 'DEV-SKEW',
      client_id: 'C-SKEW',
      client_name: 'Bar Reloj',
      delegation: 'MAD',
      terminal_id: 'TPV-2',
      timestamp: new Date(now + 45 * 60 * 1000).toISOString(),
      server_timestamp: twoMinAgo,
      system: {
        cpu_usage_percent: 10,
        ram_used_gb: 2,
        ram_total_gb: 8,
        disk_c_percent_free: 50,
        sql_service_status: 'Running'
      }
    },
    now
  );
  assert.equal(skewedOnlineTerminal.isOffline, false);
  assert.equal(skewedOnlineTerminal.hasClockSkew, true);

  // 3. Deduplicación de cambios entre sesión y Cloud Function (mismo field+summary con 3s de diferencia)
  const docChanges: ChangeLogEntry[] = [
    { timestamp: '2026-11-27T19:05:00Z', field: 'terminal_id', summary: 'Hostname: OLD -> NEW' }
  ];
  const sessionChanges = new Map<string, ChangeLogEntry[]>([
    ['DEV-STALE', [{ timestamp: '2026-11-27T19:05:03Z', field: 'terminal_id', summary: 'Hostname: OLD -> NEW' }]]
  ]);
  const recent = buildRecentReportEntries([{ ...staleServerTerminal, last_changes: docChanges }], 10, sessionChanges);
  assert.equal(recent[0]?.changes.length, 1);

  // 4. Dos TPVs distintos en la misma tienda (mismo client_id y client_name, distinto device_id e IP) NO son duplicados
  const multiTpvGroups = findDuplicateGroups([
    {
      id: 'DEV-TPV1',
      device_id: 'DEV-TPV1',
      client_id: 'SHOP1',
      client_name: 'Tienda Centro',
      delegation: 'PMI',
      terminal_id: 'CAJA-1',
      timestamp: twoMinAgo,
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.10.11' }
    },
    {
      id: 'DEV-TPV2',
      device_id: 'DEV-TPV2',
      client_id: 'SHOP1',
      client_name: 'Tienda Centro',
      delegation: 'PMI',
      terminal_id: 'CAJA-2',
      timestamp: twoMinAgo,
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running', ip_private: '192.168.10.12' }
    }
  ]);
  assert.equal(multiTpvGroups.length, 0);

  // 5. Consolidación sin pérdida de datos (conserva last_changes y database del duplicado)
  const patch = buildConsolidatedPrimaryPatch(
    {
      id: 'DEV-PRIMARY',
      device_id: 'DEV-PRIMARY',
      client_id: 'SHOP1',
      client_name: 'Tienda Centro',
      delegation: 'PMI',
      terminal_id: 'CAJA-1',
      last_changes: [{ timestamp: '2026-11-27T18:00:00Z', field: 'terminal_id', summary: 'Hostname: A -> CAJA-1' }],
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running' }
    },
    {
      id: 'SHOP1_A',
      client_id: 'SHOP1',
      client_name: 'Tienda Centro',
      delegation: 'PMI',
      terminal_id: 'A',
      last_changes: [{ timestamp: '2026-11-26T10:00:00Z', field: 'sql_service_status', summary: 'SQL Server: Running -> Stopped' }],
      database: { connected: true, blocked_processes: 0 },
      system: { cpu_usage_percent: 10, ram_used_gb: 2, ram_total_gb: 8, disk_c_percent_free: 50, sql_service_status: 'Running' }
    }
  );
  assert.equal(patch.last_changes?.length, 2);
  assert.equal(patch.database?.connected, true);
});

test('userManagement: assigns ADMIN to a.trigo, jdileo, jafernandez and USER to others', () => {
  assert.equal(INITIAL_AUTH_DIRECTORY.length, 8);
  assert.equal(isInitialAdminUid('MD9Mc4xyLbQOEHPJCggRj78DhRr1'), true);
  assert.equal(isInitialAdminUid('scw1Iyvcd2OhcOVn39B7UFCBPLK2'), true);
  assert.equal(isInitialAdminUid('ggTYIsVk1xPDytgX71BeQC8cKPv2'), true);
  assert.equal(getDefaultRoleForUid('ExKCnMOFvsSjPO6q5t1x2HQKO0l2'), 'USER');
  assert.equal(getDefaultRoleForUid('unknown-uid'), 'USER');
});

test('telemetryEvaluation: fixes mojibake and compacts long Windows shutdown paths', () => {
  assert.equal(fixMojibake('Iniciado por aplicaciÃ³n y pÃ©rdida de alimentaciÃ³n'), 'Iniciado por aplicación y pérdida de alimentación');
  assert.equal(fixMojibake('Corte de luz / ApagÃ³n brusco'), 'Corte de luz / Apagón brusco');

  const rawDetail =
    'Iniciado por proceso del sistema o aplicaciÃ³n (C:\\Windows\\SystemApps\\Microsoft.Windows.StartMenuExperienceHost_cw5n1h2txyewy\\StartMenuExperienceHost.exe (VENTOSA-TPV)).';
  const compact = formatShutdownDetail(rawDetail);
  assert.equal(compact, 'Proceso o app: StartMenuExperienceHost.exe');

  const normalized = normalizeLastShutdown({
    last_shutdown: {
      event_id: 1074,
      category: 'software_planned',
      label: 'Reinicio programado / App',
      detail: rawDetail,
      occurred_at: '2026-11-26T15:00:00Z'
    }
  });
  assert.equal(normalized?.detail, 'Proceso o app: StartMenuExperienceHost.exe');
  assert.equal(normalized?.label, 'Reinicio programado / App');
});

test('clientGrouping: groups strictly by exact client name without merging partial matches', () => {
  assert.equal(normalizeExactClientKey('  Social  '), 'social');
  assert.equal(isExactClientMatch('Social', ' SOCIAL '), true);
  assert.equal(isExactClientMatch('Social', 'Social Night Club'), false);
  assert.equal(isExactClientMatch('', ''), false);

  const baseSystem = {
    cpu_usage_percent: 10,
    ram_used_gb: 2,
    ram_total_gb: 8,
    disk_c_percent_free: 50,
    sql_service_status: 'Running'
  };

  const groups = groupTerminalsByExactClient([
    {
      id: 'DEV-SC-1',
      client_id: 'SOCIAL',
      client_name: 'TPV3',
      delegation: 'PMI',
      terminal_id: 'SC-TPV3',
      status: 'green',
      isOffline: false,
      system: baseSystem
    },
    {
      id: 'DEV-SC-2',
      client_id: ' social ',
      client_name: 'SERVER',
      delegation: 'PMI',
      terminal_id: 'SC-SERVER',
      status: 'green',
      isOffline: false,
      system: baseSystem
    },
    {
      id: 'DEV-SNC-1',
      client_id: 'Social Night Club',
      client_name: 'TPV1',
      delegation: 'PMI',
      terminal_id: 'SNC-TPV1',
      status: 'green',
      isOffline: false,
      system: baseSystem
    },
    {
      id: 'DEV-SB-1',
      client_id: 'SON BRULL',
      client_name: 'SERVER GRANDE',
      delegation: 'PMI',
      terminal_id: 'SONBRULLSERVER',
      status: 'green',
      isOffline: false,
      system: baseSystem
    },
    {
      id: 'DEV-SB-2',
      client_id: 'SON BRULL',
      client_name: 'SERVER PEQUEÑO',
      delegation: 'PMI',
      terminal_id: 'DESKTOP-0985N8B',
      status: 'amber',
      isOffline: false,
      system: baseSystem
    }
  ]);

  assert.equal(groups.length, 3);

  const socialGroup = groups.find((g) => g.key === 'social');
  const socialNightClubGroup = groups.find((g) => g.key === 'social night club');
  const sonBrullGroup = groups.find((g) => g.key === 'son brull');

  assert.ok(socialGroup);
  assert.equal(socialGroup.isMultiTerminal, true);
  assert.equal(socialGroup.terminals.length, 2);
  assert.equal(socialGroup.worstStatus, 'green');
  assert.deepEqual(socialGroup.terminals.map((t) => t.terminal_id), ['SC-SERVER', 'SC-TPV3']);

  assert.ok(socialNightClubGroup);
  assert.equal(socialNightClubGroup.isMultiTerminal, false);
  assert.equal(socialNightClubGroup.terminals.length, 1);

  assert.ok(sonBrullGroup);
  assert.equal(sonBrullGroup.isMultiTerminal, true);
  assert.equal(sonBrullGroup.terminals.length, 2);
  assert.equal(sonBrullGroup.worstStatus, 'amber');
});
