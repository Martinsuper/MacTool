// 8 槽位钉位状态表（与存量 Swift ReviewSlots / ReviewWindowManager+Pinning 对等）。
//
// 槽位顺序即 pin-next 的尝试顺序：top-right 优先。pin-next 语义与 Swift 一致：
// 当前窗口已钉时取消钉位，否则钉到首个空闲槽位；全部占用时抛错。
// 状态记录内部使用 camelCase，线缆输出同时提供 snake_case 与 camelCase 键
// （前端消费 snake_case，与存量 PinMeta 逐字段对等）。

export const PIN_SLOTS = [
  "top-right",
  "top-left",
  "bottom-right",
  "bottom-left",
  "middle-right",
  "middle-left",
  "top-center",
  "bottom-center",
] as const;

export type PinSlot = (typeof PIN_SLOTS)[number];

export const PIN_SLOT_LABELS: Record<PinSlot, string> = {
  "top-left": "左上",
  "top-center": "顶部居中",
  "top-right": "右上",
  "middle-left": "左中",
  "middle-right": "右中",
  "bottom-left": "左下",
  "bottom-center": "底部居中",
  "bottom-right": "右下",
};

export function isPinSlot(value: unknown): value is PinSlot {
  return typeof value === "string" && (PIN_SLOTS as readonly string[]).includes(value);
}

/** 槽位中文标签（未知槽位原样返回，与 Swift ReviewSlots.label 一致）。 */
export function pinSlotLabel(slot: string): string {
  return (PIN_SLOT_LABELS as Record<string, string>)[slot] ?? slot;
}

/** 单窗钉位状态（内部记录，camelCase）。 */
export interface PinStateRecord {
  label: string;
  requestId: string | null;
  pinned: boolean;
  slot: PinSlot | null;
  expanded: boolean;
  degraded: boolean;
  /** 创建时刻（Unix 秒）。 */
  createdAt: number;
  overLimit: boolean;
}

/** 线缆形状：snake_case 与 camelCase 双键（与旧前端 PinMeta 对等）。 */
export interface PinStateWire {
  request_id: string | null;
  requestId: string | null;
  pinned: boolean;
  slot: string | null;
  expanded: boolean;
  degraded: boolean;
  created_at: number;
  createdAt: number;
  over_limit: boolean;
  overLimit: boolean;
}

export function toPinStateWire(record: PinStateRecord): PinStateWire {
  return {
    request_id: record.requestId,
    requestId: record.requestId,
    pinned: record.pinned,
    slot: record.slot,
    expanded: record.expanded,
    degraded: record.degraded,
    created_at: record.createdAt,
    createdAt: record.createdAt,
    over_limit: record.overLimit,
    overLimit: record.overLimit,
  };
}

/** 单槽位占用条目（与存量 SlotOccupancyData 对等）。 */
export interface SlotOccupancyWire {
  slot: string;
  label: string;
  title: string | null;
}

export interface PinSlotTableOptions {
  now?: () => number;
}

/** 按标签维护的钉位状态表（8 槽位全局唯一占用）。 */
export class PinSlotTable {
  private readonly states = new Map<string, PinStateRecord>();
  private readonly now: () => number;

  constructor(options: PinSlotTableOptions = {}) {
    this.now = options.now ?? (() => Date.now());
  }

  /** 取或新建某标签的状态；init 可回填创建时间、请求关联与超限标记。 */
  ensure(
    label: string,
    init?: { requestId?: string | null; createdAt?: number; overLimit?: boolean },
  ): PinStateRecord {
    const existing = this.states.get(label);
    if (existing) {
      if (init?.requestId !== undefined) existing.requestId = init.requestId;
      if (init?.createdAt !== undefined) existing.createdAt = init.createdAt;
      if (init?.overLimit !== undefined) existing.overLimit = init.overLimit;
      return existing;
    }
    const created: PinStateRecord = {
      label,
      requestId: init?.requestId ?? null,
      pinned: false,
      slot: null,
      expanded: false,
      degraded: false,
      createdAt: init?.createdAt ?? Math.floor(this.now() / 1000),
      overLimit: init?.overLimit ?? false,
    };
    this.states.set(label, created);
    return created;
  }

  /** 同步某标签关联的挂起审阅请求 ID（无则解除关联）。 */
  syncRequestId(label: string, requestId: string | null): void {
    this.ensure(label).requestId = requestId;
  }

  getWire(
    label: string,
    init?: { requestId?: string | null; createdAt?: number; overLimit?: boolean },
  ): PinStateWire {
    return toPinStateWire(this.ensure(label, init));
  }

  /**
   * 钉位到指定槽位（slot 为 null 时取消钉位）。
   * 槽位被其他窗口占用时抛错（文案与 Swift 一致）。
   */
  setPin(label: string, slot: PinSlot | null): PinStateWire {
    const record = this.ensure(label);
    if (slot !== null) {
      const occupant = this.slotOccupancy().find((entry) => entry.slot === slot && entry.label !== label);
      if (occupant) {
        throw new Error(`槽位 ${pinSlotLabel(slot)} 已被 ${occupant.label} 占用`);
      }
      record.pinned = true;
      record.slot = slot;
      record.expanded = false;
      record.degraded = false;
    } else {
      record.pinned = false;
      record.slot = null;
      record.expanded = false;
    }
    return toPinStateWire(record);
  }

  /** 已钉则取消钉位，否则钉到首个空闲槽位（与 Swift pinNext 一致）。 */
  pinNext(label: string): PinStateWire {
    const record = this.ensure(label);
    if (record.pinned) {
      return this.setPin(label, null);
    }
    const occupied = new Set(
      this.slotOccupancy()
        .filter((entry) => entry.label !== label)
        .map((entry) => entry.slot),
    );
    const free = PIN_SLOTS.find((slot) => !occupied.has(slot));
    if (!free) {
      throw new Error("没有空闲槽位");
    }
    return this.setPin(label, free);
  }

  setExpanded(label: string, expanded: boolean): PinStateWire {
    const record = this.ensure(label);
    record.expanded = expanded;
    return toPinStateWire(record);
  }

  /** 已钉槽位占用列表（按 PIN_SLOTS 顺序排序；title 经回调取文档标题）。 */
  slotOccupancy(titleOf: (label: string) => string | null = () => null): SlotOccupancyWire[] {
    const occupied: SlotOccupancyWire[] = [];
    for (const record of this.states.values()) {
      if (record.pinned && record.slot !== null) {
        occupied.push({ slot: record.slot, label: record.label, title: titleOf(record.label) });
      }
    }
    occupied.sort(
      (a, b) =>
        (PIN_SLOTS as readonly string[]).indexOf(a.slot) - (PIN_SLOTS as readonly string[]).indexOf(b.slot),
    );
    return occupied;
  }

  remove(label: string): void {
    this.states.delete(label);
  }

  clear(): void {
    this.states.clear();
  }

  get size(): number {
    return this.states.size;
  }
}
