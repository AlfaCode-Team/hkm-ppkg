<?php declare(strict_types=1);

/**
 * Generates src/testdata/binary_shapes.json by calling Composer's own
 * BinaryInstaller. Nothing here writes an expected string by hand: every
 * launcher body in the corpus is the return value of
 * Composer\Installer\BinaryInstaller::generateUnixyProxyCode or
 * ::generateWindowsProxyCode, and every caller is ::determineBinaryCaller.
 *
 *   php binary_shapes.php <path-to-composer-autoload.php> <out.json>
 */

require $argv[1];

use Composer\Installer\BinaryInstaller;
use Composer\IO\BufferIO;
use Composer\Package\CompletePackage;
use Composer\Util\Filesystem;

/** Exposes the two protected generators. */
final class Probe extends BinaryInstaller
{
    public function win(string $bin, string $link): string
    {
        return $this->generateWindowsProxyCode($bin, $link);
    }

    public function unixy(string $bin, string $link): string
    {
        return $this->generateUnixyProxyCode($bin, $link);
    }
}

$tmp = sys_get_temp_dir() . '/ppkg-binary-shapes-' . getmypid();
$fs = new Filesystem();
$fs->removeDirectory($tmp);
mkdir($tmp . '/p', 0777, true);
$root = realpath($tmp) . '/p';

/** name => first bytes */
$targets = [
    'acme/tool/bin/tool'                              => "#!/usr/bin/env php\n<?php\n\necho 1;\n",
    'acme/bare/bin/bare'                              => "<?php\n\necho 1;\n",
    'acme/sh/bin/tool.sh'                             => "#!/bin/sh\necho hi\n",
    'acme/plain/bin/plain'                            => "echo hi\n",
    'phpunit/phpunit/phpunit'                         => "#!/usr/bin/env php\n<?php\n",
    'acme/node/bin/cli'                               => "#!/usr/bin/env node\n<?php\n",
    'acme/php81/bin/x'                                => "#!/usr/bin/php8.1\n<?php\n",
    'acme/opts/bin/x'                                 => "#!/usr/bin/env php -d memory_limit=-1\n<?php\n",
    'acme/envs/bin/x'                                 => "#!/usr/bin/env -S php -d x=1\n<?php\n",
    'acme/unsafe/bin/x'                               => "#!/usr/bin/env ph\$p\n<?php\n",
    'acme/dashes/bin/x'                               => "#!/usr/bin/env -i\n<?php\n",
    'acme/barephp/bin/x'                              => "#!php\n<?php\n",
    'acme/win/bin/tool.bat'                           => "@echo off\r\nphp x\r\n",
    'acme/win/bin/tool.exe'                           => "MZ\x00\x00binary",
    'acme/shopt/bin/x'                                => "#!/bin/sh -e\necho hi\n",
    'acme/ws/bin/x'                                   => "#!/usr/bin/env php\n\n  <?php\n",
    'symfony/var-dumper/Resources/bin/var-dump-server' => "#!/usr/bin/env php\n<?php\n",
    'acme/pct%dir/bin/x'                              => "#!/bin/sh\necho hi\n",
    'acme/pct%php/bin/x'                              => "#!/usr/bin/env php\n<?php\n",
];

/** Two layouts: Composer's default, and a project that moved both directories. */
$layouts = [
    ['vendor' => $root . '/vendor', 'bin' => $root . '/vendor/bin'],
    ['vendor' => $root . '/lib/vendor', 'bin' => $root . '/bin'],
];

$callers = [];
$launchers = [];

foreach ($layouts as $layout) {
    $fs->ensureDirectoryExists($layout['bin']);
    $fs->ensureDirectoryExists($layout['vendor']);
    file_put_contents($layout['vendor'] . '/autoload.php', "<?php\n");

    foreach ($targets as $rel => $head) {
        $bin = $layout['vendor'] . '/' . $rel;
        $fs->ensureDirectoryExists(dirname($bin));
        file_put_contents($bin, $head);

        $probe = new Probe(new BufferIO(), $layout['bin'], 'auto', $fs, $layout['vendor']);
        $link = $layout['bin'] . '/' . basename($rel);

        $callers[] = [
            'bin'    => $bin,
            'head'   => $head,
            'caller' => BinaryInstaller::determineBinaryCaller($bin),
        ];

        $launchers[] = [
            'kind'   => 'unixy',
            'bin'    => $bin,
            'link'   => $link,
            'vendor' => $layout['vendor'],
            'head'   => $head,
            'out'    => $probe->unixy($bin, $link),
        ];

        // installFullBinaries: the .bat sits beside the proxy, except when the
        // target IS a .bat, where it replaces it at the extensionless name.
        $batLink = substr($bin, -4) === '.bat' ? $link : $link . '.bat';
        $launchers[] = [
            'kind'   => 'bat',
            'bin'    => $bin,
            'link'   => $batLink,
            'vendor' => $layout['vendor'],
            'head'   => $head,
            'out'    => $probe->win($bin, $batLink),
        ];
    }
}

/* Shebang lines on their own, for determineBinaryCaller's regex alone. */
$lines = [
    '#!/usr/bin/env /opt/php',
    '#!php',
    '#!/usr/bin/env',
    'not a shebang',
    '#!/usr/bin/env ph$p',
    '#!/usr/bin/env -i',
    '#!/usr/bin/env -S php -d x=1',
    '#!/usr/bin/php8.1',
    "#!/usr/bin/env php  \t",
    '#!/opt/my-php+1.2/bin/php',
    '#!/usr/bin/env php -d memory_limit=-1',
    '#!/bin/sh -e',
    '#! /usr/bin/php',
    '#!/usr/bin//php',
    '#!/usr/bin/env phpdbg',
    '#!/usr/bin/env node --harmony',
    '#!C:/php/php.exe',
    '#!/usr/bin/env',
    '#!/',
    '#!',
];
$shebangDir = $tmp . '/shebangs';
$fs->ensureDirectoryExists($shebangDir);
foreach ($lines as $i => $line) {
    $f = $shebangDir . '/t' . $i;
    file_put_contents($f, $line . "\n<?php\n");
    $callers[] = [
        'bin'    => $f,
        'head'   => $line . "\n<?php\n",
        'caller' => BinaryInstaller::determineBinaryCaller($f),
    ];
}

/* Which FILES each bin-compat value produces, from installBinaries itself. */
$modes = [];
foreach (['auto', 'full', 'proxy', 'symlink'] as $compat) {
    foreach (['acme/tool/bin/tool' => 'tool', 'acme/win/bin/tool.bat' => 'tool.bat'] as $rel => $name) {
        $binDir = $tmp . '/modes/' . $compat . '/' . md5($rel);
        $fs->ensureDirectoryExists($binDir);

        $io = new BufferIO();
        $installer = new BinaryInstaller($io, $binDir, $compat, $fs, $layouts[0]['vendor']);
        $package = new CompletePackage('acme/thing', '1.0.0.0', '1.0.0');
        $package->setBinaries([$rel]);
        $installer->installBinaries($package, $layouts[0]['vendor']);

        $files = array_values(array_diff(scandir($binDir), ['.', '..']));
        sort($files);
        $modes[] = [
            'bin_compat' => $compat,
            'bin'        => $rel,
            'files'      => $files,
            // A symlink would be the one shape that is not a regular file.
            'symlinks'   => array_values(array_filter($files, static fn ($f) => is_link($binDir . '/' . $f))),
            'io'         => trim($io->getOutput()),
        ];
    }
}

/* Which declared bin paths installBinaries refuses outright. */
$unsafe = [];
foreach ([
    'bin/ok', 'bin/o k', "bin/x*", 'bin/x$y', 'bin/x`y', 'bin/x"y', 'bin/x&y', 'bin/x^y',
    'bin/x|y', 'bin/x<y', 'bin/x>y', 'bin/x(y', 'bin/x)y', 'bin/x%y', 'bin/x!y', 'bin/x;y',
    "bin/x\ty", "bin/x\ny", "bin/x\x7fy", 'bin/x-y_z.1+2',
] as $candidate) {
    $unsafe[] = ['bin' => $candidate, 'safe' => BinaryInstaller::isSafeBinPath($candidate)];
}

$out = [
    'composer'  => \Composer\Composer::getVersion(),
    'callers'   => $callers,
    'launchers' => $launchers,
    'modes'     => $modes,
    'safe'      => $unsafe,
];

$json = json_encode($out, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES);
// The corpus records relationships, not this machine's temp directory.
$json = str_replace(json_encode($root, JSON_UNESCAPED_SLASHES | JSON_PRETTY_PRINT), '"/p"', $json);
$json = str_replace(substr(json_encode($root, JSON_UNESCAPED_SLASHES), 1, -1), '/p', $json);
// The shebang and bin-compat rows live beside $root, not under it, so the two
// scrubs above miss them. $tmp carries getmypid(), so without this every
// regeneration differs from the last and `zig build parity` can never be green.
// $root's realpath form must be scrubbed first: the raw $tmp is a substring of it.
$json = str_replace(substr(json_encode($tmp, JSON_UNESCAPED_SLASHES), 1, -1), '/t', $json);

file_put_contents($argv[2], $json . "\n");
$fs->removeDirectory($tmp);

echo count($callers), " callers, ", count($launchers), " launchers, ", count($modes), " modes\n";
