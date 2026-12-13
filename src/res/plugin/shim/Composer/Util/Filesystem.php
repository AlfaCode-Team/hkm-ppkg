<?php

declare(strict_types=1);

namespace Composer\Util;

use Ppkg\UnsupportedApi;

/// Path helpers, ported from composer 2.11.2's `Util/Filesystem`.
///
/// These are pure functions over strings, so they are implemented HERE rather
/// than asked of ppkg over the bridge: there is no second source of truth to
/// drift from, and a round trip per path would be absurd. The bodies are
/// transcribed from composer's own, because the exact output matters —
/// `findShortestPath` decides the relative path a plugin writes into generated
/// PHP, and one wrong `../` is a file that does not load.
///
/// The Windows branches are transcribed but NEVER EXECUTED: nothing in this
/// package has been run on Windows, and `ppkg compat` blocks there for that
/// reason. Their presence is not a claim that they work.
class Filesystem
{
    public function normalizePath(string $path): string
    {
        $parts = [];
        $path = strtr($path, '\\', '/');
        $prefix = '';
        $absolute = '';

        if (strpos($path, '//') === 0 && \strlen($path) > 2) {
            $absolute = '//';
            $path = substr($path, 2);
        }

        if (str_contains($path, ':') && \preg_match('{^( [0-9a-z]{2,}+: (?: // (?: [a-z]: )? )? | [a-z]: )}ix', $path, $match) === 1) {
            $prefix = $match[1];
            $path = substr($path, \strlen($prefix));
        }

        if (strpos($path, '/') === 0) {
            $absolute = '/';
            $path = substr($path, 1);
        }

        $up = false;
        foreach (explode('/', $path) as $chunk) {
            if ('..' === $chunk && (\strlen($absolute) > 0 || $up)) {
                array_pop($parts);
                $up = !(\count($parts) === 0 || '..' === end($parts));
            } elseif ('.' !== $chunk && '' !== $chunk) {
                $parts[] = $chunk;
                $up = '..' !== $chunk;
            }
        }

        if ($prefix !== '') {
            $prefix = \preg_replace_callback('{(^|://)[a-z]:$}i', static fn (array $m): string => strtoupper($m[0]), $prefix) ?? $prefix;
        }

        return $prefix . $absolute . implode('/', $parts);
    }

    public function isAbsolutePath(string $path): bool
    {
        return strpos($path, '/') === 0 || substr($path, 1, 1) === ':' || strpos($path, '\\\\') === 0;
    }

    public function findShortestPath(string $from, string $to, bool $directories = false, bool $preferRelative = false): string
    {
        if (!$this->isAbsolutePath($from) || !$this->isAbsolutePath($to)) {
            throw new \InvalidArgumentException(sprintf('$from (%s) and $to (%s) must be absolute paths.', $from, $to));
        }

        $from = $this->normalizePath($from);
        $to = $this->normalizePath($to);

        if ($directories) {
            $from = rtrim($from, '/') . '/dummy_file';
        }

        if (\dirname($from) === \dirname($to)) {
            return './' . basename($to);
        }

        $commonPath = $to;
        while (
            strpos($from . '/', $commonPath . '/') !== 0
            && '/' !== $commonPath
            && \preg_match('{^[A-Z]:/?$}i', $commonPath) !== 1
        ) {
            $commonPath = strtr(\dirname($commonPath), '\\', '/');
        }

        if (0 !== strpos($from, $commonPath)) {
            return $to;
        }

        $commonPath = rtrim($commonPath, '/') . '/';
        $sourcePathDepth = substr_count((string) substr($from, \strlen($commonPath)), '/');
        $commonPathCode = str_repeat('../', $sourcePathDepth);

        if (!$preferRelative && '/' === $commonPath && $sourcePathDepth > 1) {
            return $to;
        }

        $result = $commonPathCode . substr($to, \strlen($commonPath));

        return \strlen($result) === 0 ? './' : $result;
    }

    public function ensureDirectoryExists(string $directory): void
    {
        if (!is_dir($directory)) {
            if (file_exists($directory)) {
                throw new \RuntimeException(
                    $directory . ' exists and is not a directory.'
                );
            }
            if (!@mkdir($directory, 0777, true) && !is_dir($directory)) {
                throw new \RuntimeException(
                    $directory . ' does not exist and could not be created: ' . (error_get_last()['message'] ?? 'unknown error')
                );
            }
        }
    }

    public function removeDirectory(string $directory): bool
    {
        if (!is_dir($directory)) {
            return true;
        }
        if (is_link($directory)) {
            return unlink($directory);
        }
        $it = new \RecursiveIteratorIterator(
            new \RecursiveDirectoryIterator($directory, \RecursiveDirectoryIterator::SKIP_DOTS),
            \RecursiveIteratorIterator::CHILD_FIRST
        );
        foreach ($it as $entry) {
            /** @var \SplFileInfo $entry */
            if ($entry->isDir() && !$entry->isLink()) {
                if (!@rmdir($entry->getPathname())) {
                    return false;
                }
                continue;
            }
            if (!@unlink($entry->getPathname())) {
                return false;
            }
        }
        return @rmdir($directory);
    }

    public function emptyDirectory(string $directory, bool $ensureDirectoryExists = true): void
    {
        if ($ensureDirectoryExists) {
            $this->ensureDirectoryExists($directory);
        }
        if (!is_dir($directory)) {
            return;
        }
        foreach (new \DirectoryIterator($directory) as $entry) {
            if ($entry->isDot()) {
                continue;
            }
            if ($entry->isDir() && !$entry->isLink()) {
                $this->removeDirectory($entry->getPathname());
                continue;
            }
            @unlink($entry->getPathname());
        }
    }

    public function copy(string $source, string $target): bool
    {
        if (!is_dir($source)) {
            $this->ensureDirectoryExists(\dirname($target));
            return copy($source, $target);
        }
        $this->ensureDirectoryExists($target);
        $result = true;
        foreach (new \DirectoryIterator($source) as $entry) {
            if ($entry->isDot()) {
                continue;
            }
            $result = $this->copy(
                $entry->getPathname(),
                $target . '/' . $entry->getFilename()
            ) && $result;
        }
        return $result;
    }

    public function rename(string $source, string $target): void
    {
        if (!@rename($source, $target)) {
            throw new \RuntimeException(sprintf('Could not rename "%s" to "%s".', $source, $target));
        }
    }

    public function unlink(string $path): bool
    {
        return @unlink($path);
    }

    public function rmdir(string $path): bool
    {
        return @rmdir($path);
    }

    public static function trimTrailingSlash(string $path): string
    {
        $trimmed = rtrim($path, '/\\');
        return $trimmed === '' ? $path : $trimmed;
    }

    public function relativeSymlink(string $target, string $link): bool
    {
        throw new UnsupportedApi(
            'Composer\\Util\\Filesystem::relativeSymlink()',
            'ppkg creates the links its own install needs; a plugin-created link would not be recorded in installed.json and would survive an uninstall.'
        );
    }

    public function junction(string $target, string $junction): void
    {
        throw new UnsupportedApi(
            'Composer\\Util\\Filesystem::junction()',
            'It is Windows-only, and nothing in ppkg has ever been executed on Windows.'
        );
    }
}
