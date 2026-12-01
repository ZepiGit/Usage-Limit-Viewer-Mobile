package com.usagelimits.providers

import java.security.MessageDigest

/**
 * A stable account id for a provider whose response names nobody: a truncated SHA-256 of the
 * credential, never reversible into it. A rotated key is therefore a new account.
 */
internal fun keyIdentity(key: String): String = "key-" + shortDigest(key)

/**
 * The first 8 bytes of SHA-256 over the UTF-8 bytes of [text], as 16 lowercase hex digits. Credit
 * account ids use it for the key and the team id, and the Kit computes the same digest for them
 * (`shared/test-vectors/credit-account-identity.json`).
 */
internal fun shortDigest(text: String): String =
    MessageDigest.getInstance("SHA-256").digest(text.toByteArray(Charsets.UTF_8)).take(8).joinToString("") { "%02x".format(it) }
