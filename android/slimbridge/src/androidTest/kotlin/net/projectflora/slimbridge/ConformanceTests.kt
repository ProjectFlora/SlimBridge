package net.projectflora.slimbridge

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/**
 * Runs the conformance suite (conformance/README.md) in a real WebView against
 * the Android adapter, and fails once per failed case.
 *
 * CI runs it in the `ci-conformance` workflow on an emulator, pulls the report
 * it writes to `files/conformance-report.json` (via
 * `adb exec-out run-as net.projectflora.slimbridge.test cat …`), validates the
 * report, and uploads it.
 */
@RunWith(AndroidJUnit4::class)
class ConformanceTests {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext

    @Test
    fun testSuite() {
        assertTrue("The installed WebView lacks a required feature the bridge needs", Bridge.isSupported())

        val harness = ConformanceHarness(instrumentation)
        val report = harness.runSuite()

        // Write the report before the assertions, so CI can pull it even when
        // cases fail (it is the record of what failed).
        File(context.filesDir, REPORT_NAME).writeText(report)

        val parsed = JsonValue.parse(report) as? JsonObject
        assertTrue("The report is not a JSON object", parsed != null)
        val results = (parsed!!["results"] as? JsonArray) ?: emptyList()
        val resultIds = results.mapNotNull { (it as? JsonObject)?.let { result -> (result["id"] as? JsonString)?.value } }

        // Every case must have exactly one result: a case that went missing
        // would otherwise pass unnoticed, as the schema allows any subset.
        val expectedIds = harness.cases().map { it.id }
        val problems = harness.idProblems(resultIds, expectedIds)
        assertTrue("The report does not match the case set:\n${problems.joinToString("\n")}", problems.isEmpty())

        val failures = results.mapNotNull { item ->
            val result = item as? JsonObject ?: return@mapNotNull null
            if ((result["status"] as? JsonString)?.value != "fail") return@mapNotNull null
            val id = (result["id"] as? JsonString)?.value ?: "?"
            val failure = result["failure"] as? JsonObject
            val message = (failure?.get("message") as? JsonString)?.value ?: "failed"
            // The runner writes failure.step as a JSON number, so read that
            // as well as the string form.
            val step = (failure?.get("step") as? JsonString)?.value
                ?: (failure?.get("step") as? JsonNumber)?.text
            val stepText = if (step != null && step != "null") " (step $step)" else ""
            "$id$stepText: $message"
        }
        if (failures.isNotEmpty()) {
            throw AssertionError("Conformance failures (${failures.size}):\n${failures.joinToString("\n")}")
        }
    }

    private companion object {
        const val REPORT_NAME = "conformance-report.json"
    }
}
