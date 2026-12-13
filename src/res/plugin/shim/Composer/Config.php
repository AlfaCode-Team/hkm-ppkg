<?php

declare(strict_types=1);

namespace Composer;

use Ppkg\Bridge;

/// `config`, answered by ppkg's own `settings.zig`.
///
/// Why this goes over the bridge rather than being handed over as a flat array:
/// ppkg merges four config layers per key (defaults, the machine's config.json,
/// the project, then COMPOSER_* environment variables) and interpolates
/// `{$vendor-dir}`, `{$home}` and `{$cache-dir}`. Re-deriving any of that in
/// PHP would be a second answer to a question `settings.zig` already answers
/// with a recorded corpus behind it.
class Config
{
    public const SOURCE_DEFAULT = 'default';
    public const SOURCE_COMMAND = 'command';
    public const SOURCE_UNKNOWN = 'unknown';

    public const RELATIVE_PATHS = 1;

    /** @var array<string, mixed> */
    private array $memo = [];

    public function get(string $key, int $flags = 0)
    {
        if (\array_key_exists($key, $this->memo)) {
            return $this->memo[$key];
        }
        return $this->memo[$key] = Bridge::get()->call('config.get', [
            'key' => $key,
            'relative' => ($flags & self::RELATIVE_PATHS) !== 0,
        ]);
    }

    public function has(string $key): bool
    {
        return (bool) Bridge::get()->call('config.has', ['key' => $key]);
    }

    public function all(): array
    {
        $r = Bridge::get()->call('config.all', []);
        return \is_array($r) ? $r : [];
    }

    /// DECLARED DIVERGENCE: composer's `raw()` returns the config UNPROCESSED
    /// and `all()` returns it with `{$vendor-dir}` and friends expanded. ppkg
    /// merges once and keeps one block, so both answer the merged values.
    /// A plugin reading `raw()['config']['bin-dir']` to recover the literal
    /// `{$vendor-dir}/bin` therefore sees the expanded path instead.
    public function raw(): array
    {
        return $this->all();
    }

    public function merge(array $config, string $source = self::SOURCE_UNKNOWN): void
    {
        throw new \Ppkg\UnsupportedApi(
            'Composer\\Config::merge()',
            'ppkg assembles its config layers before any plugin runs; a late merge would not reach the code that already read them.'
        );
    }

    public function getConfigSource()
    {
        throw new \Ppkg\UnsupportedApi(
            'Composer\\Config::getConfigSource()',
            'It is composer\'s writable handle on composer.json; ppkg edits the manifest through its own `jsonedit` so formatting is preserved.'
        );
    }
}
