<?php
// Point XenForo Enhanced Search (XFES) at the local Elasticsearch, create the
// index with the add-on's own analyzer and mapping, and switch search to it.
// Usage (as www-data): php -- /var/www/xf.test.local/public [index] < setup-xfes.php
// Then rebuild: php cmd.php xf-rebuild:search
$root = $argv[1] ?? '/var/www/xf.test.local/public';
$index = $argv[2] ?? 'xfbench';
require $root . '/src/XF.php';
XF::start($root);
$app = XF::setupApp('XF\Cli\App');

$config = ['host' => '127.0.0.1', 'port' => 9200, 'https' => false, 'index' => $index];
/** @var \XFES\Service\Configurer $c */
$c = $app->service('XFES:Configurer', $config);
if (!$c->test($error)) {
	fwrite(STDERR, "Elasticsearch test failed: $error\n");
	exit(1);
}
$c->saveConfig();
$c->initializeIndex($c->getAnalyzerConfig());
$c->enable(true);
echo "XFES: index {$index} on 127.0.0.1:9200, enabled\n";
