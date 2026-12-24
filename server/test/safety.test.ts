import { beforeEach, describe, expect, it } from "vitest";
import { ALICE, BOB, CAROL, TOKENS, app, auth, createItem, pool, request, resetDatabase } from "./helpers.js";

const application = app();

type Token = (typeof TOKENS)[keyof typeof TOKENS];

beforeEach(async () => {
  await resetDatabase();
});

async function pull(token: Token, since?: string, limit = 200) {
  const response = await request(application)
    .get("/sync/pull")
    .query({ limit, ...(since ? { since } : {}) })
    .set("Authorization", auth(token))
    .expect(200);
  return response.body as {
    items: Array<{ id: string; title: string }>;
    observations: Array<{ id: string }>;
    trades: Array<{ id: string }>;
    wishlistEntries: Array<{ id: string }>;
    nextCursor: string;
    hasMore: boolean;
  };
}

async function proposeTrade(from: Token, to: string, offered: unknown, requested: unknown): Promise<string> {
  const response = await request(application)
    .post("/trades")
    .set("Authorization", auth(from))
    .send({ receiverUserId: to, offeredItemIds: [offered], requestedItemIds: [requested] })
    .expect(201);
  return response.body.trade.id as string;
}

describe("pull never skips a change", () => {
  it("when one table fills a page and another table has newer rows", async () => {
    const created = [];
    for (let index = 0; index < 5; index += 1) {
      created.push(await createItem(application, "alice", { title: `Item ${index}` }));
    }
    for (let index = 0; index < 2; index += 1) {
      await request(application)
        .post(`/items/${String(created[0]!.id)}/observations`)
        .set("Authorization", auth(TOKENS.alice))
        .send({ sourceLabel: "test", valueCents: 100 + index })
        .expect(201);
    }

    const items = new Set<string>();
    const observations: string[] = [];
    let cursor: string | undefined;
    for (let page = 0; page < 20; page += 1) {
      const body = await pull(TOKENS.alice, cursor, 2);
      body.items.forEach((item) => items.add(item.id));
      observations.push(...body.observations.map((observation) => observation.id));
      cursor = body.nextCursor;
      if (!body.hasMore) break;
    }

    expect(items.size).toBe(5);
    expect(observations).toHaveLength(2);
  });

  it("when an older change commits after a newer one", async () => {
    const slow = await createItem(application, "alice", { title: "Slow" });
    const start = (await pull(TOKENS.alice)).nextCursor;

    const writer = await pool.connect();
    let first: Awaited<ReturnType<typeof pull>>;
    try {
      await writer.query("BEGIN");
      await writer.query(`UPDATE items SET title = 'Changed', change_seq = nextval('change_seq') WHERE id = $1`, [
        slow.id,
      ]);
      await createItem(application, "alice", { title: "Fast" });

      const pending = pull(TOKENS.alice, start);
      await new Promise((resolve) => setTimeout(resolve, 200));
      await writer.query("COMMIT");
      first = await pending;
    } finally {
      writer.release();
    }

    const second = await pull(TOKENS.alice, first.nextCursor);
    const titles = [...first.items, ...second.items].map((item) => item.title);
    expect(titles).toContain("Fast");
    expect(titles).toContain("Changed");
  });
});

describe("other people's data", () => {
  it("does not send someone else's trades or wishlist", async () => {
    const alice = await createItem(application, "alice");
    const bob = await createItem(application, "bob");
    await proposeTrade(TOKENS.alice, BOB, alice.id, bob.id);
    await request(application)
      .post("/wishlist")
      .set("Authorization", auth(TOKENS.bob))
      .send({ titleQuery: "secret", maxPriceCents: 1 })
      .expect(201);

    const carol = await pull(TOKENS.carol);
    expect(carol.trades).toHaveLength(0);
    expect(carol.wishlistEntries).toHaveLength(0);
    expect((await pull(TOKENS.bob)).trades).toHaveLength(1);
    expect((await pull(TOKENS.bob)).wishlistEntries).toHaveLength(1);
  });

  it("rejects edits and deletes of someone else's item", async () => {
    const item = await createItem(application, "alice", { title: "Mine" });

    await request(application)
      .patch(`/items/${String(item.id)}`)
      .set("Authorization", auth(TOKENS.bob))
      .send({ title: "Stolen", version: 1 })
      .expect(403);
    await request(application)
      .delete(`/items/${String(item.id)}`)
      .set("Authorization", auth(TOKENS.bob))
      .expect(403);
    const pushed = await request(application)
      .post("/sync/push")
      .set("Authorization", auth(TOKENS.bob))
      .send({
        changes: [
          { entityType: "item", op: "update", id: item.id, baseVersion: 1, payload: { title: "Stolen" } },
          { entityType: "item", op: "delete", id: item.id, payload: {} },
        ],
      })
      .expect(200);
    expect(pushed.body.applied).toBe(0);

    const { rows } = await pool.query(`SELECT title, is_deleted FROM items WHERE id = $1`, [item.id]);
    expect(rows[0]).toEqual({ title: "Mine", is_deleted: false });
  });
});

describe("accepting a trade", () => {
  it("fails when an offered item has been traded away since", async () => {
    const alice = await createItem(application, "alice");
    const bob = await createItem(application, "bob");
    const carol = await createItem(application, "carol");
    const toBob = await proposeTrade(TOKENS.alice, BOB, alice.id, bob.id);
    const toCarol = await proposeTrade(TOKENS.alice, CAROL, alice.id, carol.id);

    const accept = (id: string, token: Token) =>
      request(application).post(`/trades/${id}/accept`).set("Authorization", auth(token));
    await accept(toCarol, TOKENS.carol).expect(200);
    await accept(toBob, TOKENS.bob).expect(409);

    const { rows } = await pool.query<{ id: string; owner_user_id: string }>(`SELECT id, owner_user_id FROM items`);
    const owners = Object.fromEntries(rows.map((row) => [row.id, row.owner_user_id]));
    expect(owners).toEqual({ [String(alice.id)]: CAROL, [String(bob.id)]: BOB, [String(carol.id)]: ALICE });
  });
});

describe("ids in capital letters, as Swift writes them", () => {
  it("work for a trade", async () => {
    const mine = await createItem(application, "alice", { title: "Mine" });
    const theirs = await createItem(application, "bob", { title: "Theirs" });
    const response = await request(application)
      .post("/trades")
      .set("Authorization", auth(TOKENS.alice))
      .send({
        id: "ABCDEF00-0000-4000-8000-00000000000A",
        receiverUserId: BOB.toUpperCase(),
        offeredItemIds: [String(mine.id).toUpperCase()],
        requestedItemIds: [String(theirs.id).toUpperCase()],
      });
    expect(response.status, JSON.stringify(response.body)).toBe(201);
    expect(response.body.trade.requestedItemIds).toEqual([theirs.id]);
  });
});
