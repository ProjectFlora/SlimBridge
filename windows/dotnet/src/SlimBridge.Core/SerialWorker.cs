//
// Runs work off the calling thread, one action at a time and in order.
//

namespace ProjectFlora.SlimBridge;

/// <summary>
/// Runs actions on the thread pool, one at a time, in the order they were
/// given. The bridge parses the page's messages on it (spec section 10.2),
/// so that a page cannot keep the UI thread busy with parsing. It holds a
/// pool thread only while there is work.
/// </summary>
internal sealed class SerialWorker
{
    private readonly Queue<Action> _actions = new();
    private bool _running;

    /// <summary>Runs <paramref name="action"/> after every action given before it. Callable from any thread.</summary>
    public void Run(Action action)
    {
        lock (_actions)
        {
            _actions.Enqueue(action);
            if (_running) return;
            _running = true;
        }
        ThreadPool.UnsafeQueueUserWorkItem(static worker => worker.Drain(), this, preferLocal: false);
    }

    private void Drain()
    {
        while (true)
        {
            Action? action;
            lock (_actions)
            {
                if (!_actions.TryDequeue(out action))
                {
                    _running = false;
                    return;
                }
            }
            action();
        }
    }
}
