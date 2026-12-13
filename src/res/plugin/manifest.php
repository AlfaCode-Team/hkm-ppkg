<?php

declare(strict_types=1);

// Emit what the shim ACTUALLY supports, as JSON, by reading the shim.
//
//     php manifest.php [shim-dir]
//
// ## Why this is generated rather than written
//
// `plugins.zig` compares a plugin's required API surface against a manifest of
// what the shim implements, and refuses the plugin when something is missing.
// If that manifest were maintained by hand it would drift from the shim, and a
// drifted manifest fails in the worst direction: it says a member is supported
// when it is not, which is precisely the "fails part way through" outcome the
// preflight exists to prevent.
//
// ## What counts as supported
//
// A member is supported when the shim DECLARES it and the declaration does not
// throw `Ppkg\UnsupportedApi`. A method whose whole body is that throw is a
// refusal written out longhand, not an implementation — it exists so the
// message can name the member, and listing it as supported would let a plugin
// through on the strength of a method that always throws.
//
// This is a textual check on the method body. It is deliberately conservative:
// a method that throws `UnsupportedApi` down one branch only is still counted
// as UNSUPPORTED here, because this script cannot tell which branch a plugin
// will take. Refusing a plugin that might have worked costs a report; letting
// one through that throws halfway costs a wrong tree.

$shim = $argv[1] ?? (__DIR__ . '/shim');
if (!is_dir($shim)) {
    fwrite(STDERR, "manifest.php: no shim directory at $shim\n");
    exit(2);
}

$classes = [];
$methods = [];
$constants = [];
$refusals = [];

$it = new RecursiveIteratorIterator(new RecursiveDirectoryIterator($shim));
$files = [];
foreach ($it as $f) {
    if ($f->isFile() && $f->getExtension() === 'php') {
        $files[] = $f->getPathname();
    }
}
sort($files);

foreach ($files as $path) {
    $src = file_get_contents($path);
    if ($src === false) {
        fwrite(STDERR, "manifest.php: could not read $path\n");
        exit(2);
    }

    $tokens = PhpToken::tokenize($src);
    $namespace = '';
    $n = \count($tokens);

    for ($i = 0; $i < $n; $i++) {
        $t = $tokens[$i];

        if ($t->id === T_NAMESPACE) {
            $parts = '';
            for ($j = $i + 1; $j < $n; $j++) {
                if ($tokens[$j]->is([T_STRING, T_NAME_QUALIFIED, T_NS_SEPARATOR])) {
                    $parts .= $tokens[$j]->text;
                    continue;
                }
                if ($tokens[$j]->is(T_WHITESPACE)) {
                    continue;
                }
                break;
            }
            $namespace = trim($parts, '\\');
            continue;
        }

        if (!$t->is([T_CLASS, T_INTERFACE, T_TRAIT])) {
            continue;
        }
        // `Foo::class` is a T_CLASS token too; the name follows a `::`.
        if ($i > 0) {
            $prev = null;
            for ($k = $i - 1; $k >= 0; $k--) {
                if (!$tokens[$k]->is(T_WHITESPACE)) {
                    $prev = $tokens[$k];
                    break;
                }
            }
            if ($prev !== null && $prev->id === T_DOUBLE_COLON) {
                continue;
            }
        }

        // The declared name.
        $name = null;
        for ($j = $i + 1; $j < $n; $j++) {
            if ($tokens[$j]->is(T_WHITESPACE)) {
                continue;
            }
            if ($tokens[$j]->is(T_STRING)) {
                $name = $tokens[$j]->text;
            }
            break;
        }
        if ($name === null) {
            continue;
        }

        $fqcn = ($namespace !== '' ? $namespace . '\\' : '') . $name;
        $kind = $t->is(T_INTERFACE) ? 'interface' : ($t->is(T_TRAIT) ? 'trait' : 'class');

        // Traits are an implementation detail of the shim, never a Composer
        // name a plugin can reference.
        if ($kind === 'trait') {
            continue;
        }
        // Only `Composer\*` names are part of the contract a plugin sees. The
        // shim's own `Ppkg\*` classes are infrastructure.
        if (!str_starts_with($fqcn, 'Composer\\')) {
            continue;
        }

        $classes[$fqcn] = $kind;

        // Walk the body, collecting members.
        $depth = 0;
        $started = false;
        for ($j = $i; $j < $n; $j++) {
            $tx = $tokens[$j]->text;
            if ($tx === '{') {
                $depth++;
                $started = true;
                continue;
            }
            if ($tx === '}') {
                $depth--;
                if ($started && $depth === 0) {
                    break;
                }
                continue;
            }
            if (!$started || $depth !== 1) {
                continue;
            }

            if ($tokens[$j]->id === T_CONST) {
                for ($k = $j + 1; $k < $n; $k++) {
                    if ($tokens[$k]->is(T_WHITESPACE)) {
                        continue;
                    }
                    if ($tokens[$k]->is(T_STRING)) {
                        $constants[] = $fqcn . '::' . $tokens[$k]->text;
                    }
                    break;
                }
                continue;
            }

            if ($tokens[$j]->id !== T_FUNCTION) {
                continue;
            }

            // Visibility: look back for private/protected.
            $visible = true;
            for ($k = $j - 1; $k >= 0; $k--) {
                if ($tokens[$k]->is([T_WHITESPACE, T_STATIC, T_FINAL, T_ABSTRACT, T_READONLY])) {
                    continue;
                }
                if ($tokens[$k]->is([T_PRIVATE, T_PROTECTED])) {
                    $visible = false;
                }
                break;
            }

            $mname = null;
            for ($k = $j + 1; $k < $n; $k++) {
                if ($tokens[$k]->is(T_WHITESPACE)) {
                    continue;
                }
                if ($tokens[$k]->is(T_STRING)) {
                    $mname = $tokens[$k]->text;
                }
                break;
            }
            if ($mname === null || !$visible) {
                continue;
            }
            // Magic members are the fail-closed machinery itself.
            if (str_starts_with($mname, '__') && $mname !== '__construct' && $mname !== '__toString') {
                continue;
            }

            // The body, as text, so the refusal check can read it.
            $body = '';
            $bodyDepth = 0;
            $inBody = false;
            for ($k = $k; $k < $n; $k++) {
                $bx = $tokens[$k]->text;
                if ($bx === '{') {
                    $bodyDepth++;
                    $inBody = true;
                }
                if ($inBody) {
                    $body .= $bx;
                }
                if ($bx === '}') {
                    $bodyDepth--;
                    if ($inBody && $bodyDepth === 0) {
                        break;
                    }
                }
                if (!$inBody && $bx === ';') {
                    // An interface method or an abstract one: no body at all,
                    // which is a declaration and therefore supported.
                    break;
                }
            }

            if (str_contains($body, 'UnsupportedApi')) {
                $refusals[] = $fqcn . '::' . $mname;
                continue;
            }
            $methods[] = $fqcn . '::' . $mname;
        }
    }
}

ksort($classes);
sort($methods);
sort($constants);
sort($refusals);

echo json_encode([
    'contract' => 'ppkg.shim-manifest/1',
    'classes' => $classes,
    'methods' => array_values(array_unique($methods)),
    'constants' => array_values(array_unique($constants)),
    // Named explicitly so the report can say "the shim refuses this by name"
    // rather than "the shim does not have it", which are different facts.
    'refused' => array_values(array_unique($refusals)),
], JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n";
