import assert from 'node:assert/strict';
import {afterEach, beforeEach, describe, it, mock} from 'node:test';

import {
  Environment,
  SignedDataVerifier,
  VerificationException,
  VerificationStatus,
} from '@apple/app-store-server-library';

import {UntrustedPayloadError} from '../errors';
import {verifyNotificationTransaction} from './verify';

const NOW = Date.UTC(2026, 9, 26);

// Replace only cryptographic decoding; exercise the installed SDK's actual
// bundle/environment checks and our transaction + renewal verification paths.
const cryptoBoundary = SignedDataVerifier.prototype as unknown as {
  verifyJWT: (payload: string) => Promise<unknown>;
};

function transaction(environment: Environment, bundleId = 'com.aidiot.ddalgguk') {
  return JSON.stringify({
    bundleId,
    environment,
    productId: 'yearly_v2',
    originalTransactionId: '123',
    transactionId: '456',
    expiresDate: NOW + 1000,
    signedDate: NOW,
  });
}

describe('Apple environment verification', () => {
  const previousAppId = process.env.APPLE_APP_APPLE_ID;
  const previousBundleId = process.env.APPLE_BUNDLE_ID;

  beforeEach(() => {
    process.env.APPLE_APP_APPLE_ID = '123456';
    process.env.APPLE_BUNDLE_ID = 'com.aidiot.ddalgguk';
    mock.method(cryptoBoundary, 'verifyJWT', async (payload: string) =>
      JSON.parse(payload),
    );
  });

  afterEach(() => {
    mock.restoreAll();
    if (previousAppId === undefined) {
      delete process.env.APPLE_APP_APPLE_ID;
    } else {
      process.env.APPLE_APP_APPLE_ID = previousAppId;
    }
    if (previousBundleId === undefined) {
      delete process.env.APPLE_BUNDLE_ID;
    } else {
      process.env.APPLE_BUNDLE_ID = previousBundleId;
    }
  });

  for (const environment of [Environment.PRODUCTION, Environment.SANDBOX]) {
    it(`accepts ${environment} transactions and renewal grace periods`, async () => {
      const result = await verifyNotificationTransaction(transaction(environment), {
        nowMs: NOW,
        status: 4,
        signedRenewalInfo: JSON.stringify({
          environment,
          gracePeriodExpiresDate: NOW + 10000,
          autoRenewStatus: 1,
        }),
      });
      assert.equal(result.record.environment, environment);
      assert.equal(result.record.expiresAtMs, NOW + 10000);
      assert.equal(result.record.inGracePeriod, true);
      assert.equal(result.record.autoRenewing, true);
    });
  }

  it('rejects a transaction belonging to another app', async () => {
    await assert.rejects(
      verifyNotificationTransaction(
        transaction(Environment.SANDBOX, 'another.app'), {nowMs: NOW},
      ),
      UntrustedPayloadError,
    );
  });

  it('never accepts Xcode transactions through the Sandbox fallback', async () => {
    await assert.rejects(
      verifyNotificationTransaction(transaction(Environment.XCODE), {nowMs: NOW}),
      UntrustedPayloadError,
    );
  });

  it('does not retry signature failures against a different environment', async () => {
    mock.restoreAll();
    const decode = mock.method(cryptoBoundary, 'verifyJWT', async () => {
      throw new VerificationException(VerificationStatus.VERIFICATION_FAILURE);
    });
    await assert.rejects(
      verifyNotificationTransaction(transaction(Environment.SANDBOX), {nowMs: NOW}),
      UntrustedPayloadError,
    );
    assert.equal(decode.mock.callCount(), 1);
  });
});
