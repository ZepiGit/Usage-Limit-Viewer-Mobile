package com.usagelimits.providers.xai

import com.usagelimits.core.model.Severity
import com.usagelimits.core.model.SharedVectors
import com.usagelimits.core.model.SnapshotStatus
import com.usagelimits.core.model.UsageSegment
import com.usagelimits.core.model.UsageScope
import com.usagelimits.core.model.UsageSnapshot
import com.usagelimits.core.model.WindowCategory
import com.usagelimits.core.network.HttpClient
import com.usagelimits.core.network.JsonSupport
import com.usagelimits.core.network.ProviderException
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

/**
 * All fixtures are synthetic: invented amounts and periods, no captured payload and no
 * credential material of any kind. Amounts are integer cents, as the endpoint reports them.
 */
class XaiBillingParserTest {

    @Test
    fun `invalid nested reset uses flat fallback from parity vector`() {
        val root = SharedVectors.parse(
            SharedVectors.file("credit-and-xai-parser-parity.json").readText(),
            JsonElement.serializer(),
        ).jsonObject
        val vector = root.getValue("xaiInvalidNestedReset").jsonObject
        val payload = vector.getValue("payload").jsonObject
        val expect = vector.getValue("expect").jsonObject
        val window = XaiBillingParser.parseCredits(payload, Instant.parse(vector.getValue("now").jsonPrimitive.content).toEpochMilli()).single()
        assertEquals(expect.getValue("usedPercent").jsonPrimitive.double, window.usedPercent!!, 1e-9)
        assertEquals(expect.getValue("periodSeconds").jsonPrimitive.long, window.periodSeconds)
        assertEquals(Instant.parse(expect.getValue("resetAt").jsonPrimitive.content).toEpochMilli(), window.resetAt)
    }

    @Test
    fun `null product usage uses snake case alias from parity vector`() {
        val root = SharedVectors.parse(
            SharedVectors.file("credit-and-xai-parser-parity.json").readText(),
            JsonElement.serializer(),
        ).jsonObject
        val vector = root.getValue("xaiNullProductUsageAlias").jsonObject
        val window = XaiBillingParser.parseCredits(vector.getValue("payload").jsonObject, now).single()
        assertEquals(vector.getValue("expect").jsonObject.getValue("usedPercent").jsonPrimitive.double, window.usedPercent!!, 1e-9)
        assertEquals(listOf(UsageSegment("GrokBuild", 40.0)), window.segments)
    }

    @Test
    fun `product shares keep one total window and sort descending`() {
        val windows = credits("""{"config":{"creditUsagePercent":98,"usagePeriodType":"weekly",
            "productUsage":[{"product":"GrokChat","usagePercent":7},
                {"product":"GrokImagine","usagePercent":1},{"product":"GrokBuild","usagePercent":90}]}}""")
        assertEquals(1, windows.size)
        assertEquals(2.0, windows.single().remainingPercent!!, 0.0)
        assertEquals(listOf(UsageSegment("GrokBuild", 90.0), UsageSegment("GrokChat", 7.0),
            UsageSegment("GrokImagine", 1.0)), windows.single().segments)
        val merged = XaiBillingParser.merge(windows, billing(billingPayload))
        assertEquals(UsageScope.MODEL, merged.first().scope)
        assertEquals(windows.single().segments, merged.first().segments)
    }

    @Test
    fun `product aliases retain unknown names and drop missing or invalid shares`() {
        val windows = credits("""{"config":{"credit_usage_percent":64,"product_usage":[
            {"product":"FutureProduct","usage_percent":56},{"product":"GrokVoice"},
            {"product":"Zero","usage_percent":0},{"product":"Negative","usage_percent":-1},
            {"product":"TooLarge","usage_percent":101},{"product":"NaN","usage_percent":"NaN"},
            {"product":"Infinite","usage_percent":"Infinity"},{"product":"Null","usage_percent":null},
            {"product":12,"usage_percent":2},{"usage_percent":3},false,
            {"product":" ","usage_percent":4},{"product":"Broken","usage_percent":{}}]}}""")
        assertEquals(listOf(UsageSegment("FutureProduct", 56.0)), windows.single().segments)
    }

    @Test
    fun `missing product shares keep legacy credit windows`() {
        assertTrue(credits(creditsPayload).single().segments.isEmpty())
        val fromBilling = billing("""{"creditUsagePercent":25,"productUsage":[
            {"product":"GrokBuild","usagePercent":25}]}""")
        assertEquals(listOf(UsageSegment("GrokBuild", 25.0)), fromBilling.single().segments)
    }

    private val now = 1_757_400_000_000L

    /** The weekly credit view: the one xAI endpoint that reports a ready-made percentage. */
    private val creditsPayload = """
        {
          "creditUsagePercent": 34.0,
          "currentPeriod": {
            "start": "2026-09-02T00:00:00Z",
            "end": "2026-09-09T00:00:00Z",
            "type": "weekly"
          }
        }
    """.trimIndent()

    /** The monthly spend view. 4200 of 10000 cents included, on-demand untouched. */
    private val billingPayload = """
        {
          "monthlyLimit": 10000,
          "used": 4200,
          "onDemandCap": 5000,
          "onDemandUsed": 0,
          "billingPeriodStart": "2026-09-01T00:00:00Z",
          "billingPeriodEnd": "2026-10-01T00:00:00Z"
        }
    """.trimIndent()

    /** Spend past the allowance, with no explicit on-demand figure to read. */
    private val overspentPayload = """
        {
          "monthlyLimit": 10000,
          "used": 14000,
          "onDemandCap": 5000,
          "billingPeriodStart": "2026-09-01T00:00:00Z",
          "billingPeriodEnd": "2026-10-01T00:00:00Z"
        }
    """.trimIndent()

    private fun credits(raw: String) =
        XaiBillingParser.parseCredits(JsonSupport.parseObject(raw), now)

    private fun billing(raw: String) =
        XaiBillingParser.parseBilling(JsonSupport.parseObject(raw), now)

    @Test
    fun `credit view yields one weekly window with a derived period`() {
        val windows = credits(creditsPayload)

        assertEquals(1, windows.size)
        val window = windows.single()
        assertEquals("xai-credits", window.id)
        assertEquals("Weekly credits", window.label)
        assertEquals(34.0, window.usedPercent!!, 1e-9)
        assertEquals(66.0, window.remainingPercent!!, 1e-9)
        assertFalse(window.exhausted)

        // Derived from the period stamps, not assumed from the "weekly" label.
        assertEquals(604_800L, window.periodSeconds)
        assertEquals(WindowCategory.WEEKLY, window.category)
        assertEquals(Instant.parse("2026-09-09T00:00:00Z").toEpochMilli(), window.resetAt)
    }

    @Test
    fun `a credit period with no usable stamps stays uncategorised rather than guessed`() {
        val windows = credits("""{ "creditUsagePercent": 12.5 }""")

        val window = windows.single()
        assertEquals(12.5, window.usedPercent!!, 1e-9)
        assertNull(window.periodSeconds)
        assertNull(window.resetAt)
        assertEquals(WindowCategory.OTHER, window.category)
    }

    @Test
    fun `billing view splits included allowance from on-demand`() {
        val windows = billing(billingPayload)

        assertEquals(listOf("xai-monthly", "xai-on-demand"), windows.map { it.id })

        val included = windows.first()
        assertEquals("Monthly included", included.label)
        // 4200 of 10000 cents. The unit cancels out; no money is ever displayed.
        assertEquals(42.0, included.usedPercent!!, 1e-9)
        assertEquals(WindowCategory.MONTHLY, included.category)
        assertEquals(2_592_000L, included.periodSeconds)
        assertFalse(included.exhausted)
        assertEquals(Instant.parse("2026-10-01T00:00:00Z").toEpochMilli(), included.resetAt)

        val onDemand = windows[1]
        assertEquals("On-demand", onDemand.label)
        assertEquals(0.0, onDemand.usedPercent!!, 1e-9)
        assertEquals(WindowCategory.MONTHLY, onDemand.category)
        assertEquals(Instant.parse("2026-10-01T00:00:00Z").toEpochMilli(), onDemand.resetAt)
    }

    @Test
    fun `merge keeps credits first and then billing`() {
        val merged = XaiBillingParser.merge(credits(creditsPayload), billing(billingPayload))

        assertEquals(listOf("xai-credits", "xai-on-demand"), merged.map { it.id })
    }

    @Test
    fun `merge drops a billing window whose id the credit view already reported`() {
        val duplicated = credits(creditsPayload)

        val merged = XaiBillingParser.merge(duplicated, duplicated + billing(billingPayload))

        assertEquals(listOf("xai-credits", "xai-on-demand"), merged.map { it.id })
        // First occurrence wins, so the credit view stays authoritative.
        assertEquals(34.0, merged.first().usedPercent!!, 1e-9)
    }

    @Test
    fun `on-demand is omitted when the cap is zero or absent`() {
        val zeroCap = billing(
            """{ "monthlyLimit": 10000, "used": 4200, "onDemandCap": 0 }""",
        )
        assertEquals(listOf("xai-monthly"), zeroCap.map { it.id })

        val noCap = billing("""{ "monthlyLimit": 10000, "used": 4200 }""")
        assertEquals(listOf("xai-monthly"), noCap.map { it.id })
    }

    @Test
    fun `on-demand use is derived from the overage when it is not reported`() {
        val onDemand = billing(overspentPayload).single { it.id == "xai-on-demand" }

        // 14000 spent against a 10000 allowance is 4000 of the 5000 on-demand cap.
        assertEquals(80.0, onDemand.usedPercent!!, 1e-9)
        assertFalse(onDemand.exhausted)
    }

    @Test
    fun `overspending clamps the included window at one hundred percent`() {
        val included = billing(overspentPayload).single { it.id == "xai-monthly" }

        assertEquals(100.0, included.usedPercent!!, 1e-9)
        assertEquals(0.0, included.remainingPercent!!, 1e-9)
        assertTrue(included.exhausted)
    }

    @Test
    fun `snake_case payloads parse identically to camelCase ones`() {
        val snakeCredits = credits(
            """
            {
              "credit_usage_percent": 34.0,
              "current_period": { "start": "2026-09-02T00:00:00Z", "end": "2026-09-09T00:00:00Z" }
            }
            """.trimIndent(),
        )
        assertEquals(34.0, snakeCredits.single().usedPercent!!, 1e-9)
        assertEquals(604_800L, snakeCredits.single().periodSeconds)

        val snakeBilling = billing(
            """
            {
              "monthly_limit": 10000,
              "used": 4200,
              "on_demand_cap": 5000,
              "on_demand_used": 2500,
              "billing_period_start": "2026-09-01T00:00:00Z",
              "billing_period_end": "2026-10-01T00:00:00Z"
            }
            """.trimIndent(),
        )
        assertEquals(listOf("xai-monthly", "xai-on-demand"), snakeBilling.map { it.id })
        assertEquals(42.0, snakeBilling.first().usedPercent!!, 1e-9)
        assertEquals(50.0, snakeBilling[1].usedPercent!!, 1e-9)
        assertEquals(Instant.parse("2026-10-01T00:00:00Z").toEpochMilli(), snakeBilling.first().resetAt)
    }

    @Test
    fun `a zero monthly limit reports an unknown percentage instead of dividing by zero`() {
        val included = billing("""{ "monthlyLimit": 0, "used": 4200 }""").single()

        assertEquals("xai-monthly", included.id)
        assertNull(included.usedPercent)
        assertNull(included.remainingPercent)
        assertFalse(included.exhausted)
    }

    @Test
    fun `empty payloads yield no windows and merge to nothing`() {
        val emptyCredits = credits("{}")
        val emptyBilling = billing("{}")

        assertTrue(emptyCredits.isEmpty())
        assertTrue(emptyBilling.isEmpty())
        assertTrue(XaiBillingParser.merge(emptyCredits, emptyBilling).isEmpty())
    }

    // --- endpoint validation -------------------------------------------------------------
    //
    // The rule that makes runtime OIDC discovery safe: a tampered discovery document must not
    // be able to point token traffic anywhere but xAI, over TLS.

    private val provider = XaiProvider(HttpClient())

    @Test
    fun `validateEndpoint accepts https endpoints on x ai and its subdomains`() {
        assertEquals("https://x.ai", provider.validateEndpoint("https://x.ai", "token_endpoint"))
        assertEquals(
            "https://auth.x.ai/token",
            provider.validateEndpoint("https://auth.x.ai/token", "token_endpoint"),
        )
    }

    @Test
    fun `validateEndpoint rejects plaintext and foreign hosts`() {
        for (rejected in listOf("http://x.ai", "https://evil.com", "https://notx.ai")) {
            assertThrows(ProviderException.Unexpected::class.java) {
                provider.validateEndpoint(rejected, "token_endpoint")
            }
        }
    }

    @Test
    fun `validateEndpoint names the field it rejected`() {
        val failure = assertThrows(ProviderException.Unexpected::class.java) {
            provider.validateEndpoint("https://evil.com", "device_authorization_endpoint")
        }

        assertTrue(failure.message!!.contains("device_authorization_endpoint"))
    }

@Test
    fun `the production billing payloads use enum period types and cent objects`() {
        // Pins real production payload shapes captured from xAI against enum miscategorisation:
        // the type is USAGE_PERIOD_TYPE_WEEKLY, never bare "weekly"; matching that literal exactly
        // misclassifies it. The timestamp-free variant prevents a measured span from rescuing that defect.
        // These real production shapes also pin mishandled cent objects, spurious zero-cap windows
        // and rejection of the unknown history array.
        val creditsPayload = JsonSupport.parseObject(
            """
            { "config": {
                "currentPeriod": { "type": "USAGE_PERIOD_TYPE_WEEKLY",
                                   "start": "2026-09-03T18:32:26.743829+00:00",
                                   "end": "2026-09-10T18:32:26.743829+00:00" },
                "creditUsagePercent": 64.0,
                "onDemandCap": { "val": 0 }, "onDemandUsed": { "val": 0 },
                "isUnifiedBillingUser": true, "prepaidBalance": { "val": 659 },
                "productUsage": [ { "product": "GrokBuild", "usagePercent": 56.0 },
                                  { "product": "GrokVoice" } ],
                "billingPeriodEnd": "2026-09-10T18:32:26.743829+00:00" } }
            """.trimIndent()
        )
        val billingPayload = JsonSupport.parseObject(
            """
            { "config": { "monthlyLimit": { "val": 1000 }, "used": { "val": 341 },
                "onDemandCap": { "val": 0 },
                "billingPeriodStart": "2026-09-01T00:00:00+00:00",
                "billingPeriodEnd": "2026-10-01T00:00:00+00:00",
                "history": [ { "billingCycle": { "year": 2026, "month": 8 },
                               "includedUsed": { "val": 0 }, "totalUsed": { "val": 0 } } ] } }
            """.trimIndent()
        )
        val creditsWithoutPeriodTimestamps = JsonSupport.parseObject(
            """
            { "config": {
                "currentPeriod": { "type": "USAGE_PERIOD_TYPE_WEEKLY" },
                "creditUsagePercent": 64.0,
                "onDemandCap": { "val": 0 }, "onDemandUsed": { "val": 0 },
                "isUnifiedBillingUser": true, "prepaidBalance": { "val": 659 },
                "productUsage": [ { "product": "GrokBuild", "usagePercent": 56.0 },
                                  { "product": "GrokVoice" } ],
                "billingPeriodEnd": "2026-09-10T18:32:26.743829+00:00" } }
            """.trimIndent()
        )

        val creditsWindows = XaiBillingParser.parseCredits(creditsPayload, now)
        assertEquals(1, creditsWindows.size)
        assertEquals(64.0, creditsWindows.single().usedPercent!!, 0.001)
        assertEquals(listOf(UsageSegment("GrokBuild", 56.0)), creditsWindows.single().segments)
        assertEquals(WindowCategory.WEEKLY, creditsWindows.single().category)
        assertFalse(creditsWindows.any { it.id == "xai-on-demand" })

        val enumOnlyWindows = XaiBillingParser.parseCredits(creditsWithoutPeriodTimestamps, now)
        assertEquals(1, enumOnlyWindows.size)
        assertEquals(WindowCategory.WEEKLY, enumOnlyWindows.single().category)
        assertEquals(64.0, enumOnlyWindows.single().usedPercent!!, 0.001)
        assertFalse(enumOnlyWindows.any { it.id == "xai-on-demand" })

        val billingWindows = XaiBillingParser.parseBilling(billingPayload, now)
        val monthly = billingWindows.single { it.id == "xai-monthly" }
        assertEquals(34.1, monthly.usedPercent!!, 0.001)
        assertFalse(billingWindows.any { it.id == "xai-on-demand" })
    }

    // ---- absent spend must stay unknown, never read as zero ----
    @Test
    fun `all billing spend names support bare and wrapped cents in flat and enveloped payloads`() {
        val names = listOf("used", "includedUsed", "included_used", "totalUsed", "total_used")

        for (name in names) {
            for (amount in listOf(0, 900, 1400)) {
                for (value in listOf("$amount", """{"val":$amount}""")) {
                    val body = """
                        {
                          "monthlyLimit": {"val":1000},
                          "$name": $value,
                          "billingPeriodEnd": "2026-10-01T00:00:00+00:00"
                        }
                    """.trimIndent()
                    for (raw in listOf(body, """{"config":$body}""")) {
                        val included = billing(raw).single()
                        val expected = minOf(amount / 10.0, 100.0)

                        assertEquals("xai-monthly", included.id)
                        assertEquals(expected, included.usedPercent!!, 1e-9)
                        assertEquals(100.0 - expected, included.remainingPercent!!, 1e-9)
                        assertEquals(expected >= 100.0, included.exhausted)
                        assertEquals(WindowCategory.MONTHLY, included.category)
                        assertEquals(2_592_000L, included.periodSeconds)
                        assertEquals(
                            Instant.parse("2026-10-01T00:00:00Z").toEpochMilli(),
                            included.resetAt,
                        )
                    }
                }
            }
        }
    }

    @Test
    fun `missing or null current spend stays unknown even when history contains spend`() {
        val spendFields = listOf(
            "",
            """
                "used": null,
                "includedUsed": null,
                "included_used": null,
                "totalUsed": null,
                "total_used": null,
            """.trimIndent(),
        )

        for (fields in spendFields) {
            for (cap in listOf(0, 500)) {
                val windows = billing(
                    """
                    {"config":{
                      "monthlyLimit":{"val":1000},
                      $fields
                      "onDemandCap":{"val":$cap},
                      "billingPeriodEnd":"2026-10-01T00:00:00+00:00",
                      "history":[{
                        "includedUsed":{"val":900},
                        "totalUsed":{"val":1400}
                      }]
                    }}
                    """.trimIndent(),
                )

                val expectedIds = if (cap > 0) {
                    listOf("xai-monthly", "xai-on-demand")
                } else {
                    listOf("xai-monthly")
                }
                assertEquals(expectedIds, windows.map { it.id })
                for (window in windows) {
                    assertNull(window.usedPercent)
                    assertNull(window.remainingPercent)
                    assertFalse(window.exhausted)
                    assertEquals(
                        Instant.parse("2026-10-01T00:00:00Z").toEpochMilli(),
                        window.resetAt,
                    )
                }
            }
        }
    }

    @Test
    fun `explicit on-demand spend is usable without included spend`() {
        val windows = billing(
            """
            {"config":{
              "monthlyLimit":{"val":1000},
              "onDemandCap":{"val":500},
              "onDemandUsed":{"val":250}
            }}
            """.trimIndent(),
        )

        assertEquals(listOf("xai-monthly", "xai-on-demand"), windows.map { it.id })
        assertNull(windows.first().usedPercent)
        assertNull(windows.first().remainingPercent)
        assertEquals(50.0, windows[1].usedPercent!!, 1e-9)
    }

    @Test
    fun `spend aliases preserve overage derivation and explicit on-demand precedence`() {
        val names = listOf("used", "includedUsed", "included_used", "totalUsed", "total_used")
        val explicitSpends = listOf(
            "" to 80.0,
            ""","onDemandUsed":{"val":125}""" to 25.0,
            ""","on_demand_used":0""" to 0.0,
        )

        for (name in names) {
            for ((explicitSpend, expected) in explicitSpends) {
                val windows = billing(
                    """
                    {"config":{
                      "monthlyLimit":{"val":1000},
                      "$name":{"val":1400},
                      "onDemandCap":{"val":500}
                      $explicitSpend
                    }}
                    """.trimIndent(),
                )

                assertEquals(listOf("xai-monthly", "xai-on-demand"), windows.map { it.id })
                assertEquals(100.0, windows.first().usedPercent!!, 1e-9)
                assertTrue(windows.first().exhausted)
                assertEquals(expected, windows[1].usedPercent!!, 1e-9)
            }
        }
    }

    @Test
    fun `legacy used takes precedence and included spend precedes total spend`() {
        val legacy = billing(
            """
            {"config":{
              "monthlyLimit":1000,
              "used":{"val":900},
              "includedUsed":100,
              "totalUsed":200
            }}
            """.trimIndent(),
        ).single()
        assertEquals(90.0, legacy.usedPercent!!, 1e-9)

        val included = billing(
            """
            {"config":{
              "monthlyLimit":1000,
              "includedUsed":{"val":900},
              "totalUsed":100
            }}
            """.trimIndent(),
        ).single()
        assertEquals(90.0, included.usedPercent!!, 1e-9)
    }

    @Test
    fun `explicit null legacy spend does not fall through to a different spend field`() {
        val row = billing("""{"monthlyLimit":1000,"used":null,"includedUsed":{"val":900},"totalUsed":100}""").single()
        assertNull(row.usedPercent)
        assertNull(row.remainingPercent)
        assertFalse(row.exhausted)
    }

    // ---- absent percentage is unknown, independently of period metadata ----

    private val liveNow = Instant.parse("2026-09-05T12:00:00Z").toEpochMilli()

    /** Synthetic current period with no credit measurement. */
    private val untouchedWeek = """
        { "config": {
            "currentPeriod": { "type": "USAGE_PERIOD_TYPE_WEEKLY",
                               "start": "2026-09-02T00:00:00Z",
                               "end":   "2026-09-09T00:00:00Z" },
            "onDemandCap": { "val": 0 }, "onDemandUsed": { "val": 0 },
            "isUnifiedBillingUser": true } }
    """.trimIndent()

    @Test
    fun `an absent percentage inside the live period stays unknown`() {
        val windows = XaiBillingParser.parseCredits(JsonSupport.parseObject(untouchedWeek), liveNow)

        assertEquals(1, windows.size)
        val window = windows.single()
        assertEquals(XaiBillingParser.CREDITS_WINDOW_ID, window.id)
        assertNull(window.usedPercent)
        assertEquals(WindowCategory.WEEKLY, window.category)
        assertEquals(Instant.parse("2026-09-09T00:00:00Z").toEpochMilli(), window.resetAt)
        assertFalse(window.exhausted)
    }

    @Test
    fun `an absent percentage outside the period stays unknown without inventing a reset`() {
        // Neither current nor past period metadata proves zero usage.
        val afterThePeriod = Instant.parse("2026-09-20T12:00:00Z").toEpochMilli()
        assertNull(XaiBillingParser.parseCredits(JsonSupport.parseObject(untouchedWeek), afterThePeriod).single().usedPercent)

        // And with no period at all there is nothing to anchor the zero to.
        val noPeriod = """{ "config": { "isUnifiedBillingUser": true, "onDemandCap": { "val": 0 } } }"""
        assertTrue(XaiBillingParser.parseCredits(JsonSupport.parseObject(noPeriod), liveNow).isEmpty())
    }

    @Test
    fun `the flat usagePeriod fields identify the weekly window`() {
        val flat = """
            { "creditUsagePercent": 12.0,
              "usagePeriodType": "USAGE_PERIOD_TYPE_WEEKLY",
              "usagePeriodStart": "2026-09-02T00:00:00Z",
              "usagePeriodEnd":   "2026-09-09T00:00:00Z" }
        """.trimIndent()

        val window = XaiBillingParser.parseCredits(JsonSupport.parseObject(flat), liveNow).single()

        assertEquals(12.0, window.usedPercent!!, 0.001)
        assertEquals(WindowCategory.WEEKLY, window.category)
        assertEquals(604_800L, window.periodSeconds)
        assertEquals(Instant.parse("2026-09-09T00:00:00Z").toEpochMilli(), window.resetAt)

        // The flat spelling also identifies a window without inventing its percentage.
        val flatUntouched = """
            { "usagePeriodType": "USAGE_PERIOD_TYPE_WEEKLY",
              "usagePeriodStart": "2026-09-02T00:00:00Z",
              "usagePeriodEnd":   "2026-09-09T00:00:00Z" }
        """.trimIndent()
        assertNull(XaiBillingParser.parseCredits(JsonSupport.parseObject(flatUntouched), liveNow).single().usedPercent)
    }

    @Test
    fun `the unified billing view prefers measured credits over deprecated monthly fields`() {
        // The plain billing view of a unified-billing account carries the weekly figures
        // too. Reading them here keeps the weekly row when the credit view alone stops
        // answering, and merge keeps exactly one copy when both do.
        val unified = """
            { "monthlyLimit": 10000, "used": 4200, "onDemandCap": 0,
              "creditUsagePercent": 41.0,
              "usagePeriodType": "USAGE_PERIOD_TYPE_WEEKLY",
              "usagePeriodStart": "2026-09-02T00:00:00Z",
              "usagePeriodEnd":   "2026-09-09T00:00:00Z",
              "billingPeriodStart": "2026-09-01T00:00:00Z",
              "billingPeriodEnd":   "2026-10-01T00:00:00Z" }
        """.trimIndent()

        val fromBilling = XaiBillingParser.parseBilling(JsonSupport.parseObject(unified), liveNow)
        assertEquals(
            listOf(XaiBillingParser.CREDITS_WINDOW_ID),
            fromBilling.map { it.id },
        )
        assertEquals(41.0, fromBilling.first().usedPercent!!, 0.001)

        val fromCredits = XaiBillingParser.parseCredits(JsonSupport.parseObject(creditsPayload), liveNow)
        val merged = XaiBillingParser.merge(fromCredits, fromBilling)
        assertEquals(1, merged.count { it.id == XaiBillingParser.CREDITS_WINDOW_ID })
        assertEquals("the credit view's own figure wins", 34.0, merged.first().usedPercent!!, 0.001)

        // A legacy billing view has no weekly figures and keeps yielding only its own rows.
        assertEquals(
            listOf(XaiBillingParser.MONTHLY_WINDOW_ID, XaiBillingParser.ON_DEMAND_WINDOW_ID),
            billing(billingPayload).map { it.id },
        )
    }
    @Test
    fun `explicit invalid credit figures never become zero consumption in a current period`() {
        for (value in listOf("null", "true", "{}", "\"bad\"", "\"NaN\"", "-1", "101")) {
            val raw = """{"creditUsagePercent":$value,"currentPeriod":{"type":"weekly","start":"2026-09-02T00:00:00Z","end":"2026-09-09T00:00:00Z"}}"""
            val row = XaiBillingParser.parseCredits(JsonSupport.parseObject(raw), liveNow).single()
            assertNull("value=$value", row.remainingPercent)
            assertFalse(row.exhausted)
        }
    }

    @Test
    fun `only an explicitly present empty cent object defaults to zero`() {
        assertEquals(0.0, billing("""{"monthlyLimit":{"val":1000},"used":{}}""").single().usedPercent!!, 0.0)
        for (value in listOf("null", "{\"val\":null}", "{\"val\":\"bad\"}", "-1")) {
            assertNull(billing("""{"monthlyLimit":1000,"used":$value}""").single().remainingPercent)
        }
    }

    @Test
    fun `a known billing credit value replaces an unknown credit view during merge`() {
        val unknown = XaiBillingParser.parseCredits(JsonSupport.parseObject("""{"creditUsagePercent":null,"usagePeriodType":"weekly"}"""), now)
        val measured = credits("""{"creditUsagePercent":20,"usagePeriodType":"weekly"}""")
        assertEquals(80.0, XaiBillingParser.merge(unknown, measured).single().remainingPercent!!, 0.0)
    }

    @Test
    fun `explicit unknown on-demand spend is not derived from included spend`() {
        val rows = billing("""{"monthlyLimit":1000,"used":1400,"onDemandCap":500,"onDemandUsed":null}""")
        assertNull(rows.single { it.id == "xai-on-demand" }.remainingPercent)
    }

    @Test fun `malformed explicit figures produce a data warning but null stays unknown`() {
        assertTrue(XaiBillingParser.hasInvalidUsage(JsonSupport.parseObject("""{"creditUsagePercent":101}""")))
        assertTrue(XaiBillingParser.hasInvalidUsage(JsonSupport.parseObject("""{"monthlyLimit":-1}""")))
        assertFalse(XaiBillingParser.hasInvalidUsage(JsonSupport.parseObject("""{"creditUsagePercent":null,"used":{"val":null}}""")))
        assertFalse(XaiBillingParser.hasInvalidUsage(JsonSupport.parseObject("""{"used":{}}""")))
    }

    @Test fun `on-demand usage can exist without a monthly allowance response`() {
        val row = billing("""{"onDemandCap":500,"onDemandUsed":100}""").single()
        assertEquals("xai-on-demand", row.id)
        assertEquals(80.0, row.remainingPercent!!, 0.0)
    }

    @Test fun `current credits cannot be blocked by the deprecated monthly fallback`() {
        val rows = billing("""{"creditUsagePercent":20,"usagePeriodType":"weekly","monthlyLimit":1000,"used":1000}""")
        assertEquals(listOf("xai-credits"), rows.map { it.id })
        assertEquals(80.0, rows.single().remainingPercent!!, 0.0)
        assertEquals(com.usagelimits.core.model.Severity.HEALTHY,
            com.usagelimits.core.model.UsageSnapshot("synthetic", now, com.usagelimits.core.model.SnapshotStatus.OK, rows).severity)
    }

    @Test fun `new credits supersede a spent legacy allowance from the other endpoint`() {
        val measured = credits("""{"creditUsagePercent":20,"usagePeriodType":"weekly"}""")
        val legacy = billing("""{"monthlyLimit":1000,"used":1000}""")
        val rows = XaiBillingParser.merge(measured, legacy)
        assertEquals(listOf("xai-credits"), rows.map { it.id })
        assertEquals(80.0, rows.single().remainingPercent!!, 0.0)
    }

    @Test fun `unknown credits retain a measured legacy allowance as fallback`() {
        val rows = billing("""{"creditUsagePercent":null,"usagePeriodType":"weekly","monthlyLimit":1000,"used":1000}""")
        assertEquals(listOf("xai-credits", "xai-monthly"), rows.map { it.id })
        assertNull(rows.first().remainingPercent)
        assertEquals(0.0, rows.last().remainingPercent!!, 0.0)
    }

    @Test fun `on-demand is always scoped separately from the included allowance`() {
        val rows = billing("""{"creditUsagePercent":20,"usagePeriodType":"weekly","onDemandCap":100,"onDemandUsed":100}""")
        assertEquals(com.usagelimits.core.model.UsageScope.MODEL, rows.last().scope)
        assertEquals(com.usagelimits.core.model.Severity.LIMITED,
            com.usagelimits.core.model.UsageSnapshot("synthetic", now, com.usagelimits.core.model.SnapshotStatus.OK, rows).severity)
        val unknownCap = billing("""{"onDemandCap":null,"onDemandUsed":100}""").single()
        assertEquals(com.usagelimits.core.model.UsageScope.MODEL, unknownCap.scope)
    }

    // ---- the credit and monthly views of one allowance agree on availability ----

    private fun severityOf(windows: List<com.usagelimits.core.model.UsageWindow>) =
        UsageSnapshot("a", now, SnapshotStatus.OK, windows).severity

    private fun views(fields: String): Pair<Severity, Severity> {
        val monthly = XaiBillingParser.parseBilling(
            JsonSupport.parseObject("""{"monthlyLimit":10000,"used":10000,$fields}"""), now,
        )
        val credits = XaiBillingParser.merge(
            XaiBillingParser.parseCredits(JsonSupport.parseObject("""{"creditUsagePercent":100}"""), now),
            XaiBillingParser.parseBilling(JsonSupport.parseObject("{$fields}"), now),
        )
        val unified = XaiBillingParser.parseBilling(
            JsonSupport.parseObject("""{"creditUsagePercent":100,"monthlyLimit":10000,"used":10000,$fields}"""), now,
        )
        assertEquals("unified and split credit responses", severityOf(unified), severityOf(credits))
        return severityOf(monthly) to severityOf(credits)
    }

    @Test
    fun `exhausted included credits with an unused positive on-demand cap are limited, not exhausted`() {
        val payload = JsonSupport.parseObject(
            """{"creditUsagePercent":100,"monthlyLimit":10000,"used":10000,"onDemandCap":5000,"onDemandUsed":0}""",
        )
        val windows = XaiBillingParser.parseBilling(payload, now)
        assertEquals(Severity.LIMITED, severityOf(windows))
        assertEquals(100.0, windows.single { it.id == XaiBillingParser.ON_DEMAND_WINDOW_ID }.remainingPercent!!, 0.0)
        assertEquals(Severity.LIMITED to Severity.LIMITED, views(""""onDemandCap":5000,"onDemandUsed":0"""))
    }

    @Test
    fun `both pools exhausted read exhausted in either representation`() {
        assertEquals(Severity.EXHAUSTED to Severity.EXHAUSTED, views(""""onDemandCap":5000,"onDemandUsed":5000"""))
    }

    @Test
    fun `only the on-demand pool exhausted leaves the included allowance in charge`() {
        val windows = XaiBillingParser.parseBilling(
            JsonSupport.parseObject("""{"creditUsagePercent":40,"onDemandCap":5000,"onDemandUsed":5000}"""), now,
        )
        assertEquals(Severity.LIMITED, severityOf(windows))
    }

    @Test
    fun `without a proven positive cap exhausted credits stay a global block`() {
        for (fields in listOf(""""onDemandCap":0,"onDemandUsed":0""", """"onDemandUsed":0""", """"onDemandCap":"x"""", """"onDemandCap":null""")) {
            val credits = XaiBillingParser.merge(
                XaiBillingParser.parseCredits(JsonSupport.parseObject("""{"creditUsagePercent":100}"""), now),
                XaiBillingParser.parseBilling(JsonSupport.parseObject("{$fields}"), now),
            )
            assertEquals(fields, UsageScope.GLOBAL, credits.single { it.id == XaiBillingParser.CREDITS_WINDOW_ID }.scope)
            assertEquals(fields, Severity.EXHAUSTED, severityOf(credits))
        }
        // No billing answer at all is no evidence either.
        val alone = XaiBillingParser.merge(
            XaiBillingParser.parseCredits(JsonSupport.parseObject("""{"creditUsagePercent":100}"""), now), emptyList(),
        )
        assertEquals(Severity.EXHAUSTED, severityOf(alone))
    }
}
