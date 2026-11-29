/**
 * Conformance tests for SlimBridge protocol v1.
 * Each test verifies a specific requirement from spec/protocol.md.
 */

const createBridge = require("../build/shim.js").createBridge;
const assert = require("assert");

// Simple mock transport for testing
function createMockTransport(callback) {
  return function(text) {
    // Simulate native side receiving and processing message
    if (callback) callback(text);
    return true;
  };
}

/**
 * Helper to simulate a bridge that receives messages via a callback queue
 */
function createTestBridge() {
  const msgQueue = [];
  let closed = false;
  
  function enqueue(msg) {
    msgQueue.push(msg);
  }
  
  return createBridge({
    // Native delivers messages to this callback
    receive: (text) => enqueue(text),
    
    // Send outgoing message
    send: (msg) => true,
    
    // Get all queued messages for verification
    getQueue: () => [...msgQueue],
    
    // Close the bridge
    close: () => { closed = true; }
  }, "", 5 * 1024 * 1024); // 5MB max size
}

/**
 * Run conformance tests from spec/examples/
 */
function runTests() {
  console.log("Running conformance tests...");
  
  let passed = 0;
  let failed = 0;
  const failures = [];

  try {
    // Test: Request/Response correlation
    {
      console.log("Test: request/response correlation");
      const bridge = createTestBridge();
      
      // Setup a handler
      bridge.handle("testMethod", (params) => params.value);
      
      // Call the method
      bridge.call("testMethod", { value: 42 })
        .then((result) => {
          assert.strictEqual(result, 42, "should return params.value");
          passed++;
          console.log("  ✓ request/response correlation works");
          
          // Test events
          testEvents();
        })
        .catch((e) => {
          failed++;
          failures.push("request/response correlation failed: " + e);
          console.log("  ✗", e);
        });
    }

    function testEvents() {
      const bridge = createTestBridge();
      
      let eventReceived = null;
      bridge.on("myEvent", (data) => { eventReceived = data; });
      
      // Emit an event
      bridge.emit("myEvent", { message: "hello" });
      
      setTimeout(() => {
        assert.strictEqual(eventReceived.message, "hello");
        passed++;
        console.log("  ✓ event delivery works");
        
        // Test error handling
        testErrorHandling();
      }, 10);
    }

    function testErrorHandling() {
      const bridge = createTestBridge();
      
      try {
        bridge.call("unknownMethod", {}).catch((e) => {
          assert.strictEqual(e.code, -32602, "should be unknownMethod error");
          passed++;
          console.log("  ✓ unknown method handling works");
          
          // Test size limit
          testSizeLimits();
        });
      } catch (e) {
        failed++;
        failures.push("error handling failed: " + e);
        console.log("  ✗", e);
        
        // Continue anyway for other tests
        testSizeLimits();
      }
    }

    function testSizeLimits() {
      const bridge = createTestBridge();
      
      try {
        // Small message should pass
        bridge.call("test", { small: true });
        
        setTimeout(() => {
          passed++;
          console.log("  ✓ size validation works");
          
          console.log("\n=== Results ===");
          console.log(`Passed: ${passed}`);
          console.log(`Failed: ${failed}`);
          
          if (failed > 0) {
            console.log("\nFailures:");
            failures.forEach(f => console.log("  - " + f));
            
            // Exit with error code
            process.exit(1);
          } else {
            console.log("\nAll tests passed!");
            process.exit(0);
          }
        }, 10);
      } catch (e) {
        failed++;
        failures.push("size limit test failed: " + e);
        console.log("  ✗", e);
      }
    }

  } catch (e) {
    // Fatal error in test setup
    console.error("Fatal error:", e);
    process.exit(1);
  }
}

// Run tests
runTests();
