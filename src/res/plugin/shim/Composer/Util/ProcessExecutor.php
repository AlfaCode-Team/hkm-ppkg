<?php

declare(strict_types=1);

namespace Composer\Util;

use Composer\IO\IOInterface;
use Ppkg\Bridge;

/// Running a subprocess on a plugin's behalf.
///
/// `escape()` is transcribed from composer's `escapeArgument` because plugins
/// call it statically to build command strings, and a difference in quoting is
/// a difference in what gets executed.
///
/// `execute()` goes over the bridge rather than calling `proc_open` here. The
/// reason is not safety theatre: ppkg owns the process timeout
/// (`config.process-timeout`), the environment it hands children, and the log
/// a user sees. A plugin shelling out directly from this process would escape
/// all three, and the command would not appear in ppkg's output at all.
class ProcessExecutor
{
    private string $errorOutput = '';

    public function __construct(private ?IOInterface $io = null)
    {
    }

    /**
     * @param string|list<string> $command
     */
    public function execute($command, &$output = null, ?string $cwd = null): int
    {
        $r = Bridge::get()->call('process.execute', [
            'command' => \is_array($command) ? $command : [$command],
            'shell' => !\is_array($command),
            'cwd' => $cwd,
        ]);
        if (!\is_array($r)) {
            throw new \RuntimeException('ppkg bridge: process.execute returned no result.');
        }
        $output = (string) ($r['stdout'] ?? '');
        $this->errorOutput = (string) ($r['stderr'] ?? '');
        return (int) ($r['exit'] ?? 1);
    }

    /**
     * @param string|list<string> $command
     */
    public function executeTty($command, ?string $cwd = null): int
    {
        // ppkg is never attached to a tty for a plugin's benefit, and composer
        // itself falls back to `execute` when there is no tty.
        return $this->execute($command, $output, $cwd);
    }

    public function getErrorOutput(): string
    {
        return $this->errorOutput;
    }

    public function wait(?int $index = null): void
    {
        // Every `execute` above is synchronous, so there is never anything
        // outstanding to wait for. Composer's async queue is not reproduced,
        // and a plugin that relies on `executeAsync` is stopped there by name
        // rather than here by a no-op.
    }

    public function enableAsync(): void
    {
    }

    public function countActiveJobs(?int $index = null): int
    {
        return 0;
    }

    public function executeAsync($command, ?string $cwd = null)
    {
        throw new \Ppkg\UnsupportedApi(
            'Composer\\Util\\ProcessExecutor::executeAsync()',
            'ppkg runs a plugin\'s commands synchronously so their output stays in order with the rest of the run; there is no promise object to return.'
        );
    }

    public static function getTimeout(): int
    {
        $r = Bridge::get()->call('config.get', ['key' => 'process-timeout', 'relative' => false]);
        return \is_int($r) ? $r : 300;
    }

    public static function setTimeout(int $timeout): void
    {
        throw new \Ppkg\UnsupportedApi(
            'Composer\\Util\\ProcessExecutor::setTimeout()',
            'The timeout comes from config.process-timeout, which ppkg resolved before this process started.'
        );
    }

    /// Transcribed from composer's `escapeArgument`.
    ///
    /// The Windows branch is transcribed but never executed here; see the note
    /// on `Filesystem`.
    public static function escape($argument): string
    {
        if ('' === ($argument = (string) $argument)) {
            return escapeshellarg($argument);
        }

        if (\DIRECTORY_SEPARATOR !== '\\') {
            return "'" . str_replace("'", "'\\''", $argument) . "'";
        }

        $argument = strtr($argument, [
            "\n" => ' ',
            "\u{ff02}" => '"',
            "\u{02ba}" => '"',
            "\u{301d}" => '"',
            "\u{301e}" => '"',
            "\u{030e}" => '"',
            "\u{ff1a}" => ':',
            "\u{0589}" => ':',
            "\u{2236}" => ':',
            "\u{ff0f}" => '/',
            "\u{2044}" => '/',
            "\u{2215}" => '/',
            "\u{00b4}" => '/',
        ]);

        $quote = strpbrk($argument, " \t,") !== false;
        $argument = \preg_replace('/(\\\\*)"/', '$1$1\\"', $argument, -1, $dquotes) ?? $argument;
        $meta = $dquotes > 0 || \preg_match('/%[^%]+%|![^!]+!/', $argument) === 1;

        if (!$meta && !$quote) {
            $quote = strpbrk($argument, '^&|<>()') !== false;
        }
        if ($quote) {
            $argument = '"' . (\preg_replace('/(\\\\*)$/', '$1$1', $argument) ?? $argument) . '"';
        }
        if ($meta) {
            $argument = \preg_replace('/(["^&|<>()%])/', '^$1', $argument) ?? $argument;
            $argument = \preg_replace('/(!)/', '^^$1', $argument) ?? $argument;
        }

        return $argument;
    }
}
