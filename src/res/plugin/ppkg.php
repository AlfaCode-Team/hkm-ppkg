<?php

declare(strict_types=1);

// The plugin host's own infrastructure: the bridge to ppkg, and the rule that
// anything the shim does not implement STOPS the run.
//
// Why a shim at all, when `plugins.zig` argued for years that a shim "fails
// part way through, having already written some of its output": because that
// failure mode is a consequence of a shim that answers questions it does not
// know the answer to. A shim that THROWS on every unimplemented member cannot
// half-run a plugin — it stops at the first unknown call, and `preflight.php`
// has already asked, statically and before any side effect, whether such a
// call exists at all. Loud refusal is the whole design; see UnsupportedApi.

namespace Ppkg;

/// A plugin asked for a part of the Composer API this shim does not implement.
///
/// This is deliberately NOT recoverable. Catching it and continuing would
/// reintroduce exactly the half-run tree the preflight exists to prevent, so
/// the host lets it escape, reports the member by name, and exits non-zero.
final class UnsupportedApi extends \RuntimeException
{
    public function __construct(public readonly string $member, string $why = '')
    {
        parent::__construct(
            'ppkg does not implement ' . $member . '.'
            . ($why !== '' ? ' ' . $why : '')
            . ' The plugin was stopped here rather than allowed to continue with a wrong answer.'
        );
    }
}

/// Fail-closed defaults for every shim class.
///
/// PHP calls `__call` only for a method that is undefined or inaccessible, so
/// a class using this trait answers exactly the members it declares and throws
/// for the rest. The alternative — inheriting a `null`-returning base — is the
/// one thing this design must never do: a plugin that receives `null` for
/// `getInstallPath()` writes its output to the wrong place and reports success.
trait Unsupported
{
    public function __call(string $name, array $args): mixed
    {
        throw new UnsupportedApi(static::class . '::' . $name . '()');
    }

    public static function __callStatic(string $name, array $args): mixed
    {
        throw new UnsupportedApi(static::class . '::' . $name . '()');
    }

    public function __get(string $name): mixed
    {
        throw new UnsupportedApi(static::class . '::$' . $name);
    }

    public function __set(string $name, mixed $value): void
    {
        throw new UnsupportedApi(static::class . '::$' . $name);
    }
}

/// The bridge to ppkg.
///
/// Request/response over the host process's own stdin and stdout, one JSON
/// document per line: the host WRITES a request on stdout and then blocks
/// reading one response line on stdin. ppkg drives the other end of both pipes.
///
/// Why the plugin's own output does not corrupt this: the host puts an output
/// buffer around every plugin call (see host.php) and forwards what the plugin
/// printed as an `io.write` request. A plugin that writes directly to STDOUT
/// with `fwrite` would still corrupt the channel; that is reported as a
/// divergence rather than guarded against, because guarding it means replacing
/// the process's stdout, and then a PHP fatal has nowhere to go.
final class Rpc
{
    /** @var resource */
    private $in;
    /** @var resource */
    private $out;
    private int $next = 1;
    /// Trace both directions to stderr. `PPKG_BRIDGE_TRACE=1` turns it on.
    ///
    /// Kept rather than removed after debugging: a bridge stall is invisible
    /// from either side alone — ppkg sees a reply it wrote and the host sees a
    /// reply it never got — so the only way to tell them apart is to watch both
    /// ends of the same exchange.
    private bool $trace;

    public function __construct()
    {
        $this->trace = (getenv('PPKG_BRIDGE_TRACE') ?: '') !== '';
        $this->in = \defined('STDIN') ? \STDIN : \fopen('php://stdin', 'rb');
        $this->out = \defined('STDOUT') ? \STDOUT : \fopen('php://stdout', 'wb');
    }

    /// Ask ppkg a question and block for the answer.
    public function call(string $method, array $params = []): mixed
    {
        $id = $this->next++;
        $line = \json_encode(['id' => $id, 'm' => $method, 'p' => $params], \JSON_UNESCAPED_SLASHES);
        if ($line === false) {
            throw new \RuntimeException('ppkg bridge: could not encode a ' . $method . ' request: ' . \json_last_error_msg());
        }
        \fwrite($this->out, $line . "\n");
        \fflush($this->out);
        if ($this->trace) {
            \fwrite(\STDERR, "[host] -> $method (id $id)\n");
        }

        $reply = \fgets($this->in);
        if ($this->trace) {
            \fwrite(\STDERR, '[host] <- ' . ($reply === false ? 'EOF' : \rtrim($reply)) . "\n");
        }
        if ($reply === false) {
            // ppkg closed the pipe. That is a ppkg-side failure, not a plugin
            // one, and saying so matters: the plugin did nothing wrong and
            // re-running it will not help.
            throw new \RuntimeException('ppkg bridge: the pipe closed while waiting for a reply to ' . $method . '.');
        }
        $decoded = \json_decode($reply, true);
        if (!\is_array($decoded)) {
            throw new \RuntimeException('ppkg bridge: reply to ' . $method . ' was not a JSON object: ' . \rtrim($reply));
        }
        if (($decoded['id'] ?? null) !== $id) {
            // Strict pairing. A mismatched id means the two sides have lost
            // step, and continuing would answer one question with another
            // question's answer.
            throw new \RuntimeException('ppkg bridge: expected a reply to request ' . $id . ', got ' . \var_export($decoded['id'] ?? null, true) . '.');
        }
        if (isset($decoded['e'])) {
            throw new \RuntimeException('ppkg bridge: ' . $method . ' failed: ' . $decoded['e']);
        }
        return $decoded['r'] ?? null;
    }
}

/// The one bridge, shared by every shim object that needs to ask ppkg something.
final class Bridge
{
    private static ?Rpc $rpc = null;

    public static function get(): Rpc
    {
        return self::$rpc ??= new Rpc();
    }

    public static function set(Rpc $rpc): void
    {
        self::$rpc = $rpc;
    }
}
