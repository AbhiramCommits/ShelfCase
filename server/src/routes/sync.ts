import { Router } from "express";
import { pool, stableSequence } from "../db.js";
import { EPOCH, formatCursor, parseCursor } from "../cursor.js";
import { ApiError } from "../errors.js";
import { logger } from "../logger.js";
import {
  toItemDto,
  toObservationDto,
  toTradeDto,
  toWishlistDto,
  type ItemRow,
  type ObservationRow,
  type TradeRow,
  type WishlistRow,
} from "../mappers.js";
import { syncPushSchema, syncPullQuerySchema, itemCreateSchema, itemPatchSchema } from "../schemas.js";
import { insertItem, patchItem, softDeleteItem } from "../services/items.js";
import { wishlistCreateSchema, wishlistPatchSchema } from "../schemas.js";
import { randomUUID } from "node:crypto";

export type PushResultStatus = "applied" | "conflict" | "error";

export interface PushResult {
  entityType: string;
  id: string;
  op: string;
  status: PushResultStatus;
  serverItem?: unknown;
  serverVersion?: number;
  /** Set when a create landed on a row the server had already written. */
  replayed?: boolean;
  code?: string;
  message?: string;
}

export function syncRouter(): Router {
  const router = Router();

  // ---------------------------------------------------------------- push ---
  router.post("/push", async (req, res, next) => {
    try {
      const body = syncPushSchema.parse(req.body);
      const results: PushResult[] = [];

      for (const change of body.changes) {
        try {
          results.push(await applyChange(req.userId, change));
        } catch (error) {
          const message = error instanceof Error ? error.message : String(error);
          logger.warn("sync.push.change_failed", {
            requestId: req.requestId,
            entityType: change.entityType,
            id: change.id,
            op: change.op,
            error: message,
          });
          results.push({
            entityType: change.entityType,
            id: change.id,
            op: change.op,
            status: "error",
            code: error instanceof ApiError ? error.code : "APPLY_FAILED",
            message,
          });
        }
      }

      const applied = results.filter((r) => r.status === "applied").length;
      const conflicts = results.filter((r) => r.status === "conflict").length;
      const errors = results.filter((r) => r.status === "error").length;

      res.json({ results, applied, conflicts, errors });
    } catch (error) {
      next(error);
    }
  });

  // ---------------------------------------------------------------- pull ---
  router.get("/pull", async (req, res, next) => {
    try {
      const query = syncPullQuerySchema.parse(req.query);
      const cursor = parseCursor(query.since);
      const limit = query.limit;

      const stable = await stableSequence();

      // $1 page size, $2 newest safe change, $3 where the client stopped, $4 the caller (private tables only)
      const seqFilter = (table: string, timeColumn: string): { clause: string; params: unknown[] } => {
        const upToStable = `${table}.change_seq <= $2`;
        if (cursor.seq === 0 && cursor.updatedAt && cursor.updatedAt !== EPOCH) {
          return { clause: `${upToStable} AND ${table}.${timeColumn} > $3`, params: [limit, stable, cursor.updatedAt] };
        }
        return { clause: `${upToStable} AND ${table}.change_seq > $3`, params: [limit, stable, cursor.seq] };
      };

      const itemsFilter = seqFilter("i", "updated_at");
      const observationsFilter = seqFilter("po", "observed_at");
      const tradesFilter = seqFilter("t", "updated_at");
      const wishlistFilter = seqFilter("we", "created_at");

      const [items, observations, trades, wishlist] = await Promise.all([
        pool.query<ItemRow>(
          `SELECT i.* FROM items i WHERE ${itemsFilter.clause} ORDER BY i.change_seq ASC LIMIT $1`,
          itemsFilter.params,
        ),
        pool.query<ObservationRow>(
          `SELECT po.* FROM price_observations po WHERE ${observationsFilter.clause} ORDER BY po.change_seq ASC LIMIT $1`,
          observationsFilter.params,
        ),
        pool.query<TradeRow>(
          `SELECT t.*,
                  COALESCE(array_agg(ti.item_id::text) FILTER (WHERE ti.side = 'offered'), '{}')   AS offered_item_ids,
                  COALESCE(array_agg(ti.item_id::text) FILTER (WHERE ti.side = 'requested'), '{}') AS requested_item_ids
             FROM trades t
             LEFT JOIN trade_items ti ON ti.trade_id = t.id
            WHERE ${tradesFilter.clause} AND $4 IN (t.proposer_user_id, t.receiver_user_id)
            GROUP BY t.id
            ORDER BY t.change_seq ASC
            LIMIT $1`,
          [...tradesFilter.params, req.userId],
        ),
        pool.query<WishlistRow>(
          `SELECT we.* FROM wishlist_entries we WHERE ${wishlistFilter.clause} AND we.user_id = $4 ORDER BY we.change_seq ASC LIMIT $1`,
          [...wishlistFilter.params, req.userId],
        ),
      ]);

      // A full table may have more rows. Nothing after its last row may be sent yet, or the
      // cursor would jump over the rest.
      const last = [items, observations, trades, wishlist]
        .filter((result) => result.rows.length === limit)
        .map((result) => Number(result.rows[result.rows.length - 1]!.change_seq));
      const hasMore = last.length > 0;
      const upTo = hasMore ? Math.min(...last) : Math.max(stable, cursor.seq);
      const inPage = (row: { change_seq: string | number }): boolean => Number(row.change_seq) <= upTo;

      res.json({
        items: items.rows.filter(inPage).map(toItemDto),
        observations: observations.rows.filter(inPage).map(toObservationDto),
        trades: trades.rows.filter(inPage).map(toTradeDto),
        wishlistEntries: wishlist.rows.filter(inPage).map(toWishlistDto),
        nextCursor: formatCursor(null, upTo),
        hasMore,
      });
    } catch (error) {
      next(error);
    }
  });

  return router;
}

async function applyChange(
  userId: string,
  change: {
    entityType: string;
    op: string;
    id: string;
    baseVersion?: number;
    payload: Record<string, unknown>;
  },
): Promise<PushResult> {
  const base = { entityType: change.entityType, id: change.id, op: change.op };

  switch (change.entityType) {
    case "item": {
      if (change.op === "create") {
        const parsed = itemCreateSchema.parse({ ...change.payload, id: change.id });
        const { row, replayed } = await insertItem(pool, userId, parsed);
        return {
          ...base,
          status: "applied",
          serverItem: toItemDto(row),
          serverVersion: row.version,
          ...(replayed ? { replayed: true } : {}),
        };
      }
      if (change.op === "update") {
        const parsed = itemPatchSchema.parse(change.payload);
        const { version: _ignored, ...fields } = parsed;
        const result = await patchItem(pool, userId, change.id, change.baseVersion, fields);
        if (!result.row) {
          return { ...base, status: "error", code: "NOT_FOUND", message: `No item ${change.id}` };
        }
        if (result.conflict) {
          return {
            ...base,
            status: "conflict",
            serverItem: toItemDto(result.row),
            serverVersion: result.row.version,
          };
        }
        return { ...base, status: "applied", serverItem: toItemDto(result.row), serverVersion: result.row.version };
      }
      const deleted = await softDeleteItem(pool, userId, change.id);
      if (!deleted) return { ...base, status: "error", code: "NOT_FOUND", message: `No item ${change.id}` };
      return { ...base, status: "applied", serverItem: toItemDto(deleted), serverVersion: deleted.version };
    }

    case "wishlist": {
      if (change.op === "create") {
        const parsed = wishlistCreateSchema.parse({ ...change.payload, id: change.id });
        const { rows } = await pool.query<WishlistRow>(
          `INSERT INTO wishlist_entries (id, user_id, title_query, max_price_cents)
           VALUES ($1, $2, $3, $4) RETURNING *`,
          [change.id, userId, parsed.titleQuery, parsed.maxPriceCents],
        );
        return { ...base, status: "applied", serverItem: toWishlistDto(rows[0]!) };
      }
      if (change.op === "update") {
        const parsed = wishlistPatchSchema.parse(change.payload);
        const { rows } = await pool.query<WishlistRow>(
          `UPDATE wishlist_entries
              SET title_query = COALESCE($3, title_query),
                  max_price_cents = COALESCE($4, max_price_cents),
                  change_seq = nextval('change_seq')
            WHERE id = $1 AND user_id = $2
            RETURNING *`,
          [change.id, userId, parsed.titleQuery ?? null, parsed.maxPriceCents ?? null],
        );
        if (!rows[0]) return { ...base, status: "error", code: "NOT_FOUND", message: "No wishlist entry" };
        return { ...base, status: "applied", serverItem: toWishlistDto(rows[0]) };
      }
      const { rowCount } = await pool.query(`DELETE FROM wishlist_entries WHERE id = $1 AND user_id = $2`, [
        change.id,
        userId,
      ]);
      if (rowCount === 0) return { ...base, status: "error", code: "NOT_FOUND", message: "No wishlist entry" };
      return { ...base, status: "applied" };
    }

    case "trade": {
      return {
        ...base,
        status: "error",
        code: "UNSUPPORTED_ENTITY",
        message: "Trades are mutated through /trades, not the push endpoint",
      };
    }

    case "observation": {
      if (change.op === "create") {
        const itemId = String(change.payload.itemId ?? change.id);
        const sourceLabel = String(change.payload.sourceLabel ?? "unknown");
        const valueCents = Number(change.payload.valueCents ?? 0);
        const { rows } = await pool.query<ObservationRow>(
          `INSERT INTO price_observations (id, item_id, source_label, value_cents, observed_at)
           VALUES ($1, $2, $3, $4, COALESCE($5::timestamptz, now()))
           RETURNING *`,
          [randomUUID(), itemId, sourceLabel, valueCents, change.payload.observedAt ?? null],
        );
        return { ...base, status: "applied", serverItem: toObservationDto(rows[0]!) };
      }
      return { ...base, status: "error", code: "UNSUPPORTED_OP", message: `Cannot ${change.op} an observation` };
    }

    default:
      return { ...base, status: "error", code: "UNSUPPORTED_ENTITY", message: `Unknown entity ${change.entityType}` };
  }
}
