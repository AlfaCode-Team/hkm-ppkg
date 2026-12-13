<?php declare(strict_types=1);

/**
 * Generates src/testdata/version_parse.json by calling Composer's own
 * Composer\Semver\VersionParser and Composer\Semver\Semver. Nothing here writes
 * an expected string by hand: every "out" is the return value of
 * VersionParser::normalize, and every "ok" is the return value of
 * Semver::satisfies. An input Composer refuses is recorded as a refusal, with
 * the exception class and message, because a refusal is a behaviour ppkg must
 * reproduce, not a row to drop.
 *
 *   php version_parse.php <path-to-composer-autoload.php> <out.json>
 *
 * Byte-reproducibility is the contract. The inputs are a fixed hand-written list
 * plus a token fuzz driven by a linear congruential generator written out below
 * (not mt_rand, whose stream is an implementation detail of PHP). The output
 * carries no temp path, pid, timestamp or machine-specific absolute path, so two
 * runs against the same Composer release are byte-identical.
 */

require $argv[1];

use Composer\Semver\Semver;
use Composer\Semver\VersionParser;

$vp = new VersionParser();

/** @return array{ok?: mixed, refused?: array{class: string, message: string}} */
$outcome = static function (callable $f): array {
    try {
        return ['ok' => $f()];
    } catch (\Throwable $e) {
        return ['refused' => ['class' => get_class($e), 'message' => $e->getMessage()]];
    }
};

/* ── normalize ──────────────────────────────────────────────────────────────
 * Hand-written: every row is a case a reading of the source suggested, or one
 * a previous probe showed to be different from what a reasonable port guesses.
 */
$normalizeInputs = [
    // Plain numerics and the four-component padding.
    '1', '1.2', '1.2.3', '1.2.3.4', '0', '0.0', '00.01', '02', '1.02.003', 'v1', 'v2.1',
    'V1.0', 'v1.2.3', '99999.0', '100000.0', '123456.0', '1.2.3.4.5', '1.0.0.0.0', '1..0',
    '.1', '1.0.', '1.0.0.', '1.0.0 ', ' 1.0 ', "1.0.0\t", "1.0.0\n", '1.0.0-', '',
    ' ', '*', 'v', '1.*', '1.x', '1.0.x', '1.0.0.x', '1.0.0.0.x',

    // Stability: the expansion table and the separator rule.
    '1.0.0-alpha', '1.0.0-alpha1', '1.0.0-alpha.1', '1.0.0-alpha-1', '1.0.0-a1', '1.0.0-a',
    '1.0.0-beta', '1.0.0-beta2', '1.0.0-beta.2', '1.0.0-beta-2', '1.0.0-beta.2.3',
    '1.0.0-beta2-3', '1.0.0-b', '1.0.0-b2', '1.0.0-beta_2', '1.0.0_beta2', '1.0.0.beta2',
    '1.0.0beta2', '1.0.0-beta+build', '1.0.0-beta2+build.5', '1.0.0_beta', '1.0.0.beta',
    '1.0.0-RC', '1.0.0-RC1', '1.0.0-rc', '1.0.0-rc1', '1.0.0-rc.1', '1.0.0-RC.2', '1.0.0-Rc3',
    '1.0.0-patch', '1.0.0-patch1', '1.0.0-patch.10', '1.0.0-p', '1.0.0-p1', '1.0.0-p-2',
    '1.0.0-pl', '1.0.0-pl2', '1.0.0-pl.3', '1.0.0-stable', '1.0.0-STABLE', '1.0.0-Stable2',
    '1.0.0-stable-dev', '1.0.0-BETA.2', '1.0.0-Beta', '1.0.0-ALPHA', '1.0.0-x', '1.0.0-foo1',
    '1.0.0-beta.x', '1.0.0-beta.', '1.0.0-.1', '1.0.0--1', '1.0.0-1', '1.2.3-1', '1.2.3-1.2',
    '1.0.0-dev.5', '1.0.0-dev', '1.0-dev', '1.0.dev', '1.0-.dev', '1.0.0.dev', '1.0.0_dev',
    '1.0.0-DEV', '1.0.0-beta-dev', '1.0.0-beta.2-dev', '1.0.0-beta2.dev', '1.0.0-dev+x',
    '1.0.0+x-dev', '1.0.0-beta+x', '1.0.0-beta.2@dev', '1.0.0-beta2+build.5',

    // Build metadata.
    '1.0.0+build', '1.0+x', '1+1', '1.0.0+', '+1.0.0', 'dev-foo+bar', '1.0.0+a+b',

    // Stability as an @-suffix, which is stripped before the version is read.
    '1.0.0@dev', '1.0.0@beta', '1.0.0@stable', '1.0.0@RC', '1.0.0@rc', '1.0.0@foo', '1.0.0@',
    '@dev', '1.0@alpha', '1.0.x@dev', 'dev-master@dev', '1.0.0@beta@dev', '1.0+x@dev',

    // Branch names and their spellings.
    'dev-master', 'dev-1.0', 'dev-foo', 'DEV-master', 'dev-Foo', 'Dev-x', 'dev-', 'dev',
    'dev-68f72dbeb9740a814e7c47c937c955b3f130edda', 'master', 'trunk', 'default', 'Master',
    'master-dev', 'feature-x-dev', 'dev-x-dev', 'vdev', '-dev', '.dev', 'devdev',
    '1.x-dev', '1.X-dev', '1.*-dev', '1.x.x-dev', '1.0.x-dev', '1.0.*-dev', '1.0.X-dev',
    '1.0.0.x-dev', '1.0.0.0.x-dev', '1.2.3.4.5.x-dev', 'v1.x-dev', 'v1.0.x-dev', '1.x-beta',
    '1.x-alpha', '1.0.0-beta.x-dev', '1.x-DEV', '1.0.x.x-dev', '1.2.3.x-dev', '1.0.x-dev+x',
    '1.x-dev-dev', 'x-dev', '*-dev', '1.-dev', '1.0.-dev',

    // The `as` alias: normalize strips it and reads the source version.
    '1.0 as 2.0', '1.0.0 as 2.0', '1.0.0 as 2.0.0', '1.0 as 2.0@dev', 'dev-master as 1.0',
    '1.0.0-beta as 2.0', '1.0.x as 2.0', '1.x as 2.0', 'dev-foo as dev-bar', '1.0 as dev-master',
    '1.0  as  2.0', '1.0 as', '1.0 as ', '1.0 as 2.0 as 3.0', '1.0,2.0 as 3.0', '1.0 AS 2.0',
    '1.0 as1.0', '1.0as 2.0', 'as 2.0', '1.0 as 2.0 ', '1.0 as 2.0@stable', '1.0@dev as 2.0',

    // Date-based versions: the second regex, and separator replacement.
    '2024.01.02', '2024-01-02', '2024:01:02', '2024_01_02', '2024.01', '2024-01', '2024.1',
    '2024', '20240102', '20240102.05', '2024010203', '2024-01-02-dev', '2024.01.02-dev',
    '2024.01.02-beta3', '2024-01-02-beta3', '2024-01-02.5', '2024.01.02.03', '2024.01.02.03.04',
    '2024.01.02.03.04.05', '2024.01.02.03.04.05.06', '2024.01.02.03.04.05.06.07',
    '2024.01.02.03.04.05.06.07.08', '2024.01.02.03.04.05.06.07.08.09', '2024-01-02-03',
    '2024.1.2', '202401', '2024012', '20240', '2024.0', '2024.1.0.0', '2024.01.02.0',
    '2024-01-02 ', '2024-01-02-patch1', '2024-01-02-RC1', '2024-01-02+build', '2024.01.02@dev',
    '2024.01.02 as 2025.01.01', '1234-56', '1999-12-31', '3000-01-01', '2024-1-2',

    // Refusals that look like they should parse.
    '1.0.0-beta1.', 'a.b', 'latest', 'release-1', 'v1.0.0-', 'V', '1.0.0_', '1.0.0-_1',
    '1__0', '1.0.0 beta', '1.0.0 - 2.0', '1 . 0', '1,0', '~1.0', '^1.0', '>=1.0', '=1.0',
    '1.0.0.0.0.0', '1.0.0.0.beta1', '1.2.3-beta-4', '1.0.0-beta-', '1.0.0-beta.-1',
    '1.0.0-rc.1.2', '1.0.0-rc.1-2', '1.0.0-rc-1.2',
];

/* ── token fuzz ─────────────────────────────────────────────────────────────
 * A linear congruential generator, written out, so the stream never changes
 * under a PHP upgrade. Tokens are the pieces a real version string is built
 * from, plus the pieces that break it, so refusals and accepts both occur.
 */
$tokens = [
    '0', '1', '2', '9', '10', '00', '99999', '123456', '2024', '01', '02', '.', '.', '.',
    '-', '-', '_', '+', '@', ' ', ',', '#', 'v', 'V', 'as', 'dev', 'dev-', 'DEV', 'x', 'X',
    '*', 'beta', 'beta', 'alpha', 'a', 'b', 'RC', 'rc', 'patch', 'pl', 'p', 'stable',
    'master', 'trunk', 'default', 'Beta', 'Stable', ':', 'a1', 'z',
];

$state = 20260412;
$next = static function (int $n) use (&$state): int {
    $state = ($state * 1103515245 + 12345) & 0x7fffffff;
    return $state % $n;
};

$fuzzNormalize = [];
for ($i = 0; $i < 2400; $i++) {
    $len = 1 + $next(9);
    $s = '';
    for ($j = 0; $j < $len; $j++) {
        $s .= $tokens[$next(count($tokens))];
    }
    $fuzzNormalize[] = $s;
    // A third of the fuzz is an `as` alias built from two fuzz strings.
    if ($next(3) === 0) {
        $a = '';
        $b = '';
        for ($j = 0, $n = 1 + $next(4); $j < $n; $j++) $a .= $tokens[$next(count($tokens))];
        for ($j = 0, $n = 1 + $next(4); $j < $n; $j++) $b .= $tokens[$next(count($tokens))];
        $fuzzNormalize[] = $a . ' as ' . $b;
    }
}

$normalizeRows = [];
$seen = [];
foreach (array_merge($normalizeInputs, $fuzzNormalize) as $in) {
    if (isset($seen[$in])) continue;
    $seen[$in] = true;
    $normalizeRows[] = ['in' => $in] + $outcome(static fn () => $vp->normalize($in));
}

/* ── satisfies (constraint parsing) ─────────────────────────────────────────
 * Semver::satisfies normalises the version, calls parseConstraints and matches.
 * The version list is fixed and normal; the constraint is the variable.
 */
$probeVersions = [
    '0.0.1.0', '0.9.9.0', '1.0.0.0', '1.2.0.0', '1.2.3.0', '1.9999999.9999999.9999999-dev',
    '2.0.0.0-alpha1', '2.0.0.0-beta2', '2.0.0.0-RC1', '2.0.0.0', '2.1.0.0-patch1',
    '3.0.0.0-dev', 'dev-master', 'dev-foo',
];

$constraintInputs = [
    '*', '', ' ', 'x', 'X', '*.*', 'x.x', 'v*', 'v*.*', 'any', '1.0', '1.0.0', '1.2.3.4',
    '=1.0', '==1.0', '!=1.0', '<>1.0', '>1.0', '>=1.0', '<1.0', '<=1.0', '>= 1.0',
    '>=1.0 <2.0', '>=1.0,<2.0', '>=1.0, <2.0', '>= 1.0 < 2.0', '>=1.0 || <0.5', '>1.0 !=1.5',
    '1.0 - 2.0', '1.0.0 - 2.0', '1.0 -2.0', '1.0-2.0', '1.0- 2.0', '1 - 2',
    '^1.2', '^1.2.3', '^0.2', '^0.0.3', '^0', '^1.0.0-beta', '^1.2.3-beta2', '^1.2@dev',
    '^1.x', '^1.2.*', '^ 1.2', '^1.0 ^2.0', '^1.2.3.4', '^v1.2', '^1.0@beta',
    '~1.2', '~1.2.3', '~1.2.3.4', '~1', '~0.1', '~1.0-beta', '~ 1.2', '~>1.2', '~~1.2',
    '~1.2@dev', '~0.0', '~1.2.3-beta',
    '1.2.*', '1.*', '1.x', '1.X', '1.2.x', '1.*.*', '1.x.x', '1.2.x-dev', '1.x-dev',
    '1.2.x.x', '*.1', '1.*.3', '1.2.*-dev',
    '1.0 as 2.0', '^1.0 as 1.1', '1.0.0 as 2.0.0', '>=1.0 as 2.0', 'dev-master as 1.0',
    '1.0 as dev-master', '^1.0@dev as 2.0',
    '1.0 || 2.0', '1.0 | 2.0', '1.0 || 2.0 || 3.0', '1.0||2.0', '>=1.0 || 2.0 - 3.0',
    '1.0 , 2.0', '1.0,2.0', '>=1.0,<2.0|>=3.0',
    '@dev', '@stable', '1.0@dev', '1.0@stable', '1.0@beta', '1.0@RC', '1.0@alpha', '1.0@foo',
    '>=1.0@dev', '*@dev', '1.0.0@', '1.2.3@stable', '1.0@DEV',
    'feature-x-dev', 'feature-x-dev#abc', 'master-dev', 'dev-feature-x', 'dev-master', 'dev-master#abc', 'dev-foo#abc', 'dev-foo@dev', 'dev-master || dev-foo',
    '1.x-dev#abc', '1.2.x-dev#deadbeef', 'master', 'trunk', '^dev-master', '>=dev-master',
    '1.0.x-dev', '>=1.0.x-dev', '<1.0.x-dev', '>=1.0-dev', '<=1.0-dev',
    '>=1.0-beta', '>=1.0-beta2', '<2.0-beta', '>=1.0-RC', '<1.0.0-patch1',
    '>=1.0.0-beta.2', '>=1.0.0-beta2-3', '>=2.0.0-alpha1', '1.0.0-beta.2', '1.0.0-RC1',
    '1.0 - 2.0 || 3.0', '1.0 - 2.0,3.0', '1.0 - 2.0 - 3.0',
    '~>1.0', '~>1.0.0', '~>', '>', '<', '>=', '==', '!', '||', '|', ',', ', ', ' ,',
    '1.0 ||', '|| 1.0', '1.0 &&', '1.0 , , 2.0', 'a || b', '1.0 junk', '1.0.0.0.0',
    '>=1.0 2.0', '1.0 2.0', '=>1.0', '=<1.0', '<=>1.0', '1.0 as', 'as 1.0', 'v1.0 as v2.0',
    '1.2 as 1.3@dev',
];

$constraintFuzz = [];
$cops = ['', '', '^', '~', '>=', '<', '>', '<=', '==', '!=', '~>', '=', '*', '@', ' ', ','];
$ctoks = ['1', '2', '0', '.', '.', 'x', '*', '-', '-dev', 'beta', 'RC', '#', '||', '|', ' ', ' - ',
    ' as ', '@dev', 'dev-master', '3', '10'];
for ($i = 0; $i < 900; $i++) {
    $s = $cops[$next(count($cops))] . $ctoks[$next(count($ctoks))];
    for ($j = 0, $n = $next(6); $j < $n; $j++) {
        $s .= $ctoks[$next(count($ctoks))];
    }
    if ($next(4) === 0) {
        $s .= ' ' . $cops[$next(count($cops))] . $ctoks[$next(count($ctoks))];
    }
    $constraintFuzz[] = $s;
}

$constraintRows = [];
$seenC = [];
foreach (array_merge($constraintInputs, $constraintFuzz) as $c) {
    if (isset($seenC[$c])) continue;
    $seenC[$c] = true;
    foreach ($probeVersions as $v) {
        $constraintRows[] = ['version' => $v, 'constraint' => $c]
            + $outcome(static fn () => Semver::satisfies($v, $c));
    }
}

$out = [
    'composer'   => \Composer\Composer::getVersion(),
    'probe'      => 'Composer\\Semver\\VersionParser::normalize, Composer\\Semver\\Semver::satisfies',
    'normalize'  => $normalizeRows,
    'satisfies'  => $constraintRows,
];

// One row per line, so a change to Composer's answer is a reviewable diff.
$row = static fn (array $r): string => json_encode($r, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_THROW_ON_ERROR);
$lines = [];
$lines[] = "{";
$lines[] = "  \"composer\": " . json_encode($out['composer']) . ",";
$lines[] = "  \"probe\": " . json_encode($out['probe']) . ",";
$lines[] = "  \"normalize\": [";
foreach ($normalizeRows as $i => $r) $lines[] = "    " . $row($r) . ($i < count($normalizeRows) - 1 ? "," : "");
$lines[] = "  ],";
$lines[] = "  \"satisfies\": [";
foreach ($constraintRows as $i => $r) $lines[] = "    " . $row($r) . ($i < count($constraintRows) - 1 ? "," : "");
$lines[] = "  ]";
$lines[] = "}";
file_put_contents($argv[2], implode("\n", $lines) . "\n");

$ok = count(array_filter($normalizeRows, static fn ($r) => isset($r['ok'])));
echo count($normalizeRows), " normalize rows (", $ok, " accepted), ",
    count($constraintRows), " satisfies rows\n";
