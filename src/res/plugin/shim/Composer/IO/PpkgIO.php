<?php

declare(strict_types=1);

namespace Composer\IO;

use Composer\Config;
use Ppkg\Bridge;

/// The `IOInterface` ppkg hands a plugin.
///
/// Everything a plugin prints is forwarded to ppkg over the bridge rather than
/// written to this process's stdout, because stdout IS the bridge — see
/// `Ppkg\Rpc`. ppkg then prints it through `report.zig`, so plugin output is
/// styled and prefixed the same way as the rest of a ppkg run instead of
/// arriving as raw composer markup.
///
/// Interactive methods return their DEFAULT rather than throwing. That is what
/// composer does: `ConsoleIO::askQuestion` checks `isInteractive()` first and,
/// when false, hands the question to symfony's helper with non-interactive
/// input, which returns the question's default. ppkg is always non-interactive,
/// so `isInteractive()` is false and the default is the faithful answer. A
/// throw here would be a DIVERGENCE, not caution: it would stop plugins that
/// composer runs to completion.
final class PpkgIO implements IOInterface
{
    /** @var array<string, array{username: string|null, password: string|null}> */
    private array $authentications = [];

    public function __construct(private readonly bool $verbose = false, private readonly bool $debug = false)
    {
    }

    public function isInteractive()
    {
        return false;
    }

    public function isVerbose()
    {
        return $this->verbose || $this->debug;
    }

    public function isVeryVerbose()
    {
        return $this->debug;
    }

    public function isDebug()
    {
        return $this->debug;
    }

    public function isDecorated()
    {
        // ppkg decides its own colouring in `report.zig`, from its own
        // --ansi/--no-ansi handling and tty probe. Saying "not decorated" here
        // keeps a plugin from emitting raw escape sequences that would then be
        // double-styled on the way out.
        return false;
    }

    public function write($messages, bool $newline = true, int $verbosity = self::NORMAL)
    {
        $this->emit('out', $messages, $newline, $verbosity);
    }

    public function writeError($messages, bool $newline = true, int $verbosity = self::NORMAL)
    {
        $this->emit('err', $messages, $newline, $verbosity);
    }

    public function writeRaw($messages, bool $newline = true, int $verbosity = self::NORMAL)
    {
        $this->emit('out', $messages, $newline, $verbosity, raw: true);
    }

    public function writeErrorRaw($messages, bool $newline = true, int $verbosity = self::NORMAL)
    {
        $this->emit('err', $messages, $newline, $verbosity, raw: true);
    }

    public function overwrite($messages, bool $newline = true, ?int $size = null, int $verbosity = self::NORMAL)
    {
        // ppkg's reporter has no cursor control and a package manager's log is
        // usually piped. Composer's own overwrite degrades to a plain write
        // when the output is not decorated, which is the state reported above.
        $this->emit('out', $messages, $newline, $verbosity);
    }

    public function overwriteError($messages, bool $newline = true, ?int $size = null, int $verbosity = self::NORMAL)
    {
        $this->emit('err', $messages, $newline, $verbosity);
    }

    public function ask(string $question, $default = null)
    {
        $this->emit('err', $question, true, self::DEBUG);
        return $default;
    }

    public function askConfirmation(string $question, bool $default = true)
    {
        $this->emit('err', $question, true, self::DEBUG);
        return $default;
    }

    public function askAndValidate(string $question, callable $validator, ?int $attempts = null, $default = null)
    {
        $this->emit('err', $question, true, self::DEBUG);
        // Composer runs the validator on the default too — the helper validates
        // whatever it is about to return — so a plugin that rejects its own
        // default fails here exactly as it would there.
        return $validator($default);
    }

    public function askAndHideAnswer(string $question)
    {
        $this->emit('err', $question, true, self::DEBUG);
        return null;
    }

    public function select(string $question, array $choices, $default, $attempts = false, string $errorMessage = 'Value "%s" is invalid', bool $multiselect = false)
    {
        $this->emit('err', $question, true, self::DEBUG);
        return $multiselect ? [(string) $default] : (string) $default;
    }

    public function getAuthentications()
    {
        return $this->authentications;
    }

    public function hasAuthentication(string $repositoryName)
    {
        return isset($this->authentications[$repositoryName]);
    }

    public function getAuthentication(string $repositoryName)
    {
        return $this->authentications[$repositoryName] ?? ['username' => null, 'password' => null];
    }

    public function setAuthentication(string $repositoryName, string $username, ?string $password = null)
    {
        $this->authentications[$repositoryName] = ['username' => $username, 'password' => $password];
    }

    public function loadConfiguration(Config $config)
    {
        // ppkg owns credential resolution (`auth.zig`), and it has already
        // resolved them before this process started. Composer uses this hook to
        // seed `$authentications` from config; ppkg deliberately does NOT hand
        // the plugin its tokens. A plugin that needs one gets the empty pair
        // from `getAuthentication` and whatever it does with that is reported
        // rather than silently credentialed.
    }

    // ── PSR-3, implemented but not inherited ─────────────────────────────────
    //
    // See the divergence note on `IOInterface`: these exist so every CALL a
    // plugin makes works, even though this object is not an instance of
    // `\Psr\Log\LoggerInterface`.

    public function emergency($message, array $context = []): void
    {
        $this->log('emergency', $message, $context);
    }

    public function alert($message, array $context = []): void
    {
        $this->log('alert', $message, $context);
    }

    public function critical($message, array $context = []): void
    {
        $this->log('critical', $message, $context);
    }

    public function error($message, array $context = []): void
    {
        $this->log('error', $message, $context);
    }

    public function warning($message, array $context = []): void
    {
        $this->log('warning', $message, $context);
    }

    public function notice($message, array $context = []): void
    {
        $this->log('notice', $message, $context);
    }

    public function info($message, array $context = []): void
    {
        $this->log('info', $message, $context);
    }

    public function debug($message, array $context = []): void
    {
        $this->log('debug', $message, $context);
    }

    public function log($level, $message, array $context = []): void
    {
        $severe = \in_array($level, ['emergency', 'alert', 'critical', 'error', 'warning'], true);
        $this->emit($severe ? 'err' : 'out', (string) $message, true, \in_array($level, ['debug', 'info'], true) ? self::VERBOSE : self::NORMAL);
    }

    /// Forward one message to ppkg.
    ///
    /// Composer's markup (`<info>`, `<error>`, `<comment>`, `<fg=...>`) is
    /// stripped rather than translated: ppkg's reporter chooses its own
    /// emphasis, and passing the tags through would print literal angle
    /// brackets in a log. The tag NAME is kept as the channel hint so ppkg can
    /// still tell an error line from an informational one.
    private function emit(string $stream, $messages, bool $newline, int $verbosity, bool $raw = false): void
    {
        if ($verbosity > self::NORMAL && !$this->isVerbose()) {
            return;
        }
        if ($verbosity >= self::VERY_VERBOSE && !$this->isDebug()) {
            return;
        }
        foreach ((array) $messages as $message) {
            $text = (string) $message;
            $kind = $stream;
            if (!$raw && \preg_match('{<(info|error|warning|comment)>}', $text, $m) === 1) {
                $kind = $m[1] === 'info' || $m[1] === 'comment' ? $stream : $m[1];
            }
            if (!$raw) {
                $text = \preg_replace('{</?[a-zA-Z][^>]*>}', '', $text) ?? $text;
            }
            Bridge::get()->call('io.write', [
                'stream' => $kind,
                'text' => $text,
                'newline' => $newline,
                'verbosity' => $verbosity,
            ]);
        }
    }
}
