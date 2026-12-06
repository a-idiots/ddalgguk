import assert from 'node:assert/strict';
import {describe, it} from 'node:test';

import {
  PurchaseRecord,
  isRecordActive,
  isStaleAgainst,
  mergeRecord,
  recordKey,
  summarize,
} from './entitlement';

const NOW = Date.UTC(2026, 7, 17, 12, 0, 0);
const DAY = 24 * 60 * 60 * 1000;

function record(overrides: Partial<PurchaseRecord> = {}): PurchaseRecord {
  return {
    productId: 'lifetime_v1',
    kind: 'lifetime',
    source: 'app_store',
    environment: 'Production',
    transactionId: '2000000111',
    latestTransactionId: '2000000111',
    purchaseDateMs: NOW - 10 * DAY,
    expiresAtMs: null,
    inGracePeriod: false,
    isPending: false,
    autoRenewing: null,
    revokedAtMs: null,
    revocationReason: null,
    isFamilyShared: false,
    storeState: null,
    signedAtMs: NOW,
    lastVerifiedAtMs: NOW,
    ...overrides,
  };
}

function subscription(overrides: Partial<PurchaseRecord> = {}): PurchaseRecord {
  return record({
    productId: 'yearly_v2',
    kind: 'subscription',
    transactionId: '2000000222',
    expiresAtMs: NOW + 30 * DAY,
    autoRenewing: true,
    ...overrides,
  });
}

describe('isRecordActive', () => {
  it('grants a lifetime purchase forever', () => {
    assert.equal(isRecordActive(record(), NOW), true);
    assert.equal(isRecordActive(record(), NOW + 3650 * DAY), true);
  });

  it('grants a subscription only until it expires', () => {
    const sub = subscription();
    assert.equal(isRecordActive(sub, NOW), true);
    assert.equal(isRecordActive(sub, NOW + 31 * DAY), false);
  });

  it('never grants a revoked purchase', () => {
    assert.equal(
      isRecordActive(record({revokedAtMs: NOW - DAY}), NOW),
      false,
    );
  });

  it('never grants an unpaid purchase, even a lifetime one', () => {
    assert.equal(isRecordActive(record({isPending: true}), NOW), false);
  });

  it('treats a subscription with no expiry as not entitling', () => {
    assert.equal(
      isRecordActive(subscription({expiresAtMs: null}), NOW),
      false,
    );
  });
});

describe('summarize', () => {
  it('reports no entitlement when there are no records', () => {
    const summary = summarize({}, NOW);
    assert.equal(summary.isPro, false);
    assert.equal(summary.activeProductId, null);
    assert.equal(summary.expiresAtMs, null);
  });

  it('reports the subscription expiry when only a subscription is active', () => {
    const sub = subscription();
    const summary = summarize({a: sub}, NOW);
    assert.equal(summary.isPro, true);
    assert.equal(summary.activeProductId, 'yearly_v2');
    assert.equal(summary.activeKind, 'subscription');
    assert.equal(summary.expiresAtMs, sub.expiresAtMs);
  });

  it('lets a lifetime purchase outrank an expired subscription', () => {
    const summary = summarize(
      {
        lifetime: record(),
        expired: subscription({expiresAtMs: NOW - DAY}),
      },
      NOW,
    );
    assert.equal(summary.isPro, true);
    assert.equal(summary.activeKind, 'lifetime');
    // A lifetime entitlement has no expiry to report.
    assert.equal(summary.expiresAtMs, null);
  });

  it('keeps a lifetime purchase when the subscription is revoked', () => {
    // The regression this guards: a refund notification for an old annual
    // subscription must not revoke a later lifetime purchase.
    const summary = summarize(
      {
        lifetime: record(),
        refunded: subscription({revokedAtMs: NOW - DAY}),
      },
      NOW,
    );
    assert.equal(summary.isPro, true);
    assert.equal(summary.activeProductId, 'lifetime_v1');
  });

  it('reports the longest-running subscription', () => {
    const summary = summarize(
      {
        short: subscription({
          transactionId: 'a',
          expiresAtMs: NOW + 5 * DAY,
        }),
        long: subscription({
          transactionId: 'b',
          productId: 'yearly_v1',
          expiresAtMs: NOW + 100 * DAY,
        }),
      },
      NOW,
    );
    assert.equal(summary.activeProductId, 'yearly_v1');
    assert.equal(summary.expiresAtMs, NOW + 100 * DAY);
  });

  it('honours a still-valid legacy annual subscription', () => {
    const summary = summarize(
      {legacy: subscription({productId: 'yearly_v1'})},
      NOW,
    );
    assert.equal(summary.isPro, true);
    assert.equal(summary.activeProductId, 'yearly_v1');
  });
});

describe('recordKey', () => {
  it('strips characters Firestore cannot use in a field path', () => {
    assert.equal(
      recordKey('play_store', 'GPA.3300-1234-5678-90123'),
      'play_store_GPA_3300-1234-5678-90123',
    );
  });

  it('is stable for Apple transaction ids', () => {
    assert.equal(recordKey('app_store', '2000000111'), 'app_store_2000000111');
  });
});

describe('isStaleAgainst', () => {
  it('drops an older snapshot', () => {
    const existing = subscription({signedAtMs: NOW});
    const incoming = subscription({
      signedAtMs: NOW - DAY,
      expiresAtMs: NOW - DAY,
    });
    assert.equal(isStaleAgainst(incoming, existing), true);
  });

  it('accepts a newer snapshot even when it shortens the entitlement', () => {
    // A paused Play subscription: the authoritative re-read must be able to
    // pull the expiry back to now.
    const existing = subscription({signedAtMs: NOW - DAY});
    const incoming = subscription({signedAtMs: NOW, expiresAtMs: NOW});
    assert.equal(isStaleAgainst(incoming, existing), false);
  });

  it('rejects a revocation older than the current snapshot', () => {
    const existing = subscription({signedAtMs: NOW + DAY});
    const incoming = subscription({signedAtMs: NOW, revokedAtMs: NOW});
    assert.equal(isStaleAgainst(incoming, existing), true);
  });

  it('falls back to not shortening when timestamps are missing', () => {
    const existing = subscription({signedAtMs: null});
    const incoming = subscription({signedAtMs: null, expiresAtMs: NOW});
    assert.equal(isStaleAgainst(incoming, existing), true);
  });
});

describe('mergeRecord', () => {
  it('adds a record that is not there yet', () => {
    const merged = mergeRecord({}, subscription());
    assert.deepEqual(Object.keys(merged), ['app_store_2000000222']);
  });

  it('replaces a record with a newer snapshot', () => {
    const key = 'app_store_2000000222';
    const existing = {[key]: subscription({signedAtMs: NOW - DAY})};
    const renewed = subscription({
      signedAtMs: NOW,
      expiresAtMs: NOW + 395 * DAY,
    });
    const merged = mergeRecord(existing, renewed);
    assert.equal(merged[key]?.expiresAtMs, NOW + 395 * DAY);
  });

  it('replaces the plan when a subscriber switches monthly to annual', () => {
    // Apple keeps the originalTransactionId across a plan change inside a
    // subscription group, so the upgrade lands on the existing record instead
    // of leaving both plans active side by side.
    const key = 'app_store_2000000222';
    const monthly = subscription({
      productId: 'monthly_v1',
      signedAtMs: NOW - DAY,
      expiresAtMs: NOW + 10 * DAY,
      latestTransactionId: '3000000001',
    });
    const upgraded = subscription({
      productId: 'yearly_v2',
      signedAtMs: NOW,
      expiresAtMs: NOW + 365 * DAY,
      latestTransactionId: '3000000002',
      purchaseDateMs: NOW,
    });
    const merged = mergeRecord({[key]: monthly}, upgraded);
    assert.deepEqual(Object.keys(merged), [key]);
    assert.equal(merged[key]?.productId, 'yearly_v2');
    assert.equal(merged[key]?.expiresAtMs, NOW + 365 * DAY);
  });

  it('keeps the newer expiry when an out-of-order payload arrives', () => {
    // EXPIRED delivered after DID_RENEW: the renewal must survive.
    const key = 'app_store_2000000222';
    const renewed = subscription({
      signedAtMs: NOW,
      expiresAtMs: NOW + 395 * DAY,
    });
    const staleExpiry = subscription({
      signedAtMs: NOW - 60 * 1000,
      expiresAtMs: NOW - DAY,
    });
    const merged = mergeRecord({[key]: renewed}, staleExpiry);
    assert.equal(merged[key]?.expiresAtMs, NOW + 395 * DAY);
  });

  it('keeps a newer renewal when an old refund arrives late', () => {
    const key = 'app_store_2000000222';
    const current = subscription({signedAtMs: NOW});
    const staleRefund = subscription({
      signedAtMs: NOW - DAY,
      expiresAtMs: NOW - DAY,
      revokedAtMs: NOW - DAY,
      revocationReason: 'refunded_other',
    });
    const merged = mergeRecord({[key]: current}, staleRefund);
    assert.equal(merged[key]?.revokedAtMs, null);
    assert.equal(isRecordActive(merged[key] as PurchaseRecord, NOW), true);
  });

  it('does not let a delayed refund undo REFUND_REVERSED for a lifetime purchase', () => {
    const reversed = record({signedAtMs: NOW});
    const key = recordKey(reversed.source, reversed.transactionId);
    const refund = record({
      signedAtMs: NOW - DAY,
      revokedAtMs: NOW - DAY,
      revocationReason: 'refunded_other',
    });
    assert.equal(summarize(mergeRecord({[key]: reversed}, refund), NOW).isPro, true);
  });

  it('applies a current refund and then a newer reversal', () => {
    const current = record({signedAtMs: NOW - DAY});
    const key = recordKey(current.source, current.transactionId);
    const refund = record({signedAtMs: NOW, revokedAtMs: NOW});
    const refunded = mergeRecord({[key]: current}, refund);
    assert.equal(summarize(refunded, NOW).isPro, false);
    const reversed = mergeRecord(refunded, record({signedAtMs: NOW + 1}));
    assert.equal(summarize(reversed, NOW).isPro, true);
  });

  it('does not let a replayed pre-refund snapshot restore access', () => {
    const refund = record({signedAtMs: NOW, revokedAtMs: NOW});
    const key = recordKey(refund.source, refund.transactionId);
    for (const signedAtMs of [NOW - 1, NOW, null]) {
      const merged = mergeRecord({[key]: refund}, record({signedAtMs}));
      assert.equal(summarize(merged, NOW).isPro, false);
    }
  });

  it('still applies refunds when ordering timestamps are unavailable', () => {
    const current = record({signedAtMs: null});
    const key = recordKey(current.source, current.transactionId);
    const refund = record({signedAtMs: null, revokedAtMs: NOW});
    assert.equal(summarize(mergeRecord({[key]: current}, refund), NOW).isPro, false);
  });

  it('ignores a freshly signed refund of an older subscription period', () => {
    const current = subscription({latestTransactionId: 'renewal', purchaseDateMs: NOW});
    const key = recordKey(current.source, current.transactionId);
    const oldPeriodRefund = subscription({
      latestTransactionId: 'previous-period',
      purchaseDateMs: NOW - DAY,
      signedAtMs: NOW + 1,
      revokedAtMs: NOW,
    });
    const merged = mergeRecord({[key]: current}, oldPeriodRefund);
    assert.equal(merged[key]?.latestTransactionId, 'renewal');
    assert.equal(summarize(merged, NOW).isPro, true);
  });
});
