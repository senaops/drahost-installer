<?php

/**
 * DraHost Installer - Pterodactyl Panel helper.
 *
 * Bootstraps the installed Pterodactyl Panel (Laravel) application and uses the
 * official Panel services to perform operations that the Application API does
 * not expose (admin user creation with password hashing, least-privilege
 * application API key creation, egg import/export/update, node YAML config,
 * and a real Panel -> Wings connectivity check through the Panel's own
 * DaemonConfigurationRepository).
 *
 * Every command prints a JSON object to stdout (or writes it to --output=<path>
 * with mode 0600) and exits 0 on success. Failures produce {"ok":false,...}
 * and a non-zero exit code. Secrets are never passed on the command line: the
 * admin password is read from --password-file and generated API keys are
 * written to the JSON result only.
 *
 * Usage: php panel-helper.php <command> [--option=value ...]
 */

declare(strict_types=1);

error_reporting(E_ALL & ~E_DEPRECATED & ~E_USER_DEPRECATED);
ini_set('display_errors', 'stderr');

final class HelperFailure extends RuntimeException
{
    public function __construct(string $message, public readonly int $exitCode = 1)
    {
        parent::__construct($message);
    }
}

/** @var array<string,string|bool> $OPTIONS */
$OPTIONS = [];
/** @var list<string> $POSITIONAL */
$POSITIONAL = [];
$COMMAND = '';
$OUTPUT_PATH = null;
$APP_BOOTSTRAPPED = false;
/** @var list<string> $TEMP_FILES */
$TEMP_FILES = [];

/**
 * Write JSON result to --output (0600, atomic) or stdout.
 */
function emit_json(array $data): void
{
    global $OUTPUT_PATH;
    $flags = JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT;
    $json = json_encode($data, $flags);
    if ($json === false) {
        throw new RuntimeException('Unable to encode JSON result: ' . json_last_error_msg());
    }
    if (is_string($OUTPUT_PATH) && $OUTPUT_PATH !== '') {
        atomic_write($OUTPUT_PATH, $json . "\n", 0600);
    } else {
        fwrite(STDOUT, $json . "\n");
    }
}

function atomic_write(string $path, string $content, int $mode = 0600): void
{
    $dir = dirname($path);
    if (!is_dir($dir) && !mkdir($dir, 0700, true) && !is_dir($dir)) {
        throw new RuntimeException("Cannot create directory: {$dir}");
    }
    $tmp = $path . '.tmp.' . getmypid() . '.' . bin2hex(random_bytes(4));
    $old = umask(0077);
    try {
        if (file_put_contents($tmp, $content, LOCK_EX) === false) {
            throw new RuntimeException("Cannot write temporary file: {$tmp}");
        }
        chmod($tmp, $mode);
        if (!rename($tmp, $path)) {
            throw new RuntimeException("Cannot move temporary file into place: {$path}");
        }
    } finally {
        if (is_file($tmp)) {
            @unlink($tmp);
        }
        umask($old);
    }
}

function opt(string $name, ?string $default = null): ?string
{
    global $OPTIONS;
    if (!array_key_exists($name, $OPTIONS)) {
        return $default;
    }
    return $OPTIONS[$name] === true ? '1' : (string) $OPTIONS[$name];
}

function req_opt(string $name): string
{
    $value = opt($name);
    if ($value === null || $value === '') {
        throw new HelperFailure("Missing required option --{$name}");
    }
    return $value;
}

function flag(string $name): bool
{
    $value = opt($name);
    return $value !== null && !in_array(strtolower($value), ['0', 'false', 'no', 'off', ''], true);
}

function bootstrap_panel(): void
{
    global $APP_BOOTSTRAPPED;
    if ($APP_BOOTSTRAPPED) {
        return;
    }
    $panelDir = rtrim((string) (opt('panel-dir') ?? getenv('PANEL_DIR') ?: '/var/www/pterodactyl'), '/');
    if (!is_file($panelDir . '/vendor/autoload.php') || !is_file($panelDir . '/bootstrap/app.php')) {
        throw new HelperFailure("Pterodactyl Panel was not found at {$panelDir} (missing vendor/autoload.php or bootstrap/app.php).");
    }
    require_once $panelDir . '/vendor/autoload.php';
    /** @var \Illuminate\Foundation\Application $app */
    $app = require $panelDir . '/bootstrap/app.php';
    $app->make(\Illuminate\Contracts\Console\Kernel::class)->bootstrap();
    $APP_BOOTSTRAPPED = true;
}

function app_instance(): \Illuminate\Foundation\Application
{
    bootstrap_panel();
    return \Illuminate\Container\Container::getInstance();
}

function normalize_exception(Throwable $e): string
{
    $message = trim($e->getMessage());
    if ($e instanceof \Illuminate\Validation\ValidationException) {
        $parts = [];
        foreach ($e->errors() as $field => $messages) {
            $parts[] = $field . ': ' . implode('; ', $messages);
        }
        if ($parts !== []) {
            $message = implode(' | ', $parts);
        }
    }
    if ($e instanceof \Pterodactyl\Exceptions\Model\DataValidationException) {
        $message = 'Panel validation failed: ' . $e->getMessage();
    }
    if (strlen($message) > 1200) {
        $message = substr($message, 0, 1200) . '...';
    }
    $where = basename($e->getFile()) . ':' . $e->getLine();
    return $message !== '' ? "{$message} ({$where})" : get_class($e) . " ({$where})";
}

/** mbstring is a Pterodactyl requirement, but keep pure validation usable without it. */
function helper_strlen(string $value): int
{
    return function_exists('mb_strlen') ? mb_strlen($value) : strlen($value);
}

function helper_lower(string $value): string
{
    return function_exists('mb_strtolower') ? mb_strtolower($value) : strtolower($value);
}

/**
 * Validate a single egg definition before touching the Panel.
 *
 * Mirrors the validation performed by Pterodactyl's Egg model and
 * EggParserService closely enough to reject broken files with a helpful
 * message, while not rejecting eggs that Pterodactyl itself accepts.
 *
 * @return array{name:string,version:string}
 */
function validate_egg(array $egg, string $source): array
{
    $prefix = $source !== '' ? "[{$source}] " : '';
    $version = $egg['meta']['version'] ?? null;
    if (!is_string($version) || !in_array($version, ['PTDL_v1', 'PTDL_v2'], true)) {
        throw new HelperFailure($prefix . 'unsupported or missing meta.version (expected PTDL_v1 or PTDL_v2).');
    }
    $name = $egg['name'] ?? null;
    if (!is_string($name) || trim($name) === '') {
        throw new HelperFailure($prefix . 'egg is missing a non-empty "name".');
    }
    $name = trim($name);
    if (helper_strlen($name) > 191) {
        throw new HelperFailure($prefix . 'egg name is longer than 191 characters.');
    }
    $author = $egg['author'] ?? null;
    if (!is_string($author) || filter_var($author, FILTER_VALIDATE_EMAIL) === false) {
        throw new HelperFailure($prefix . "egg author must be a valid email address (got: " . (is_scalar($author) ? (string) $author : gettype($author)) . ').');
    }

    if ($version === 'PTDL_v2') {
        $images = $egg['docker_images'] ?? null;
        if (!is_array($images) || $images === []) {
            throw new HelperFailure($prefix . 'PTDL_v2 egg must contain a non-empty "docker_images" object.');
        }
        foreach ($images as $label => $image) {
            if (!is_string($image) || trim($image) === '') {
                throw new HelperFailure($prefix . "docker_images entry '{$label}' must be a non-empty string.");
            }
        }
    } else {
        $images = $egg['images'] ?? null;
        $image = $egg['image'] ?? null;
        $hasImages = (is_array($images) && $images !== []) || (is_string($image) && trim($image) !== '');
        if (!$hasImages) {
            throw new HelperFailure($prefix . 'PTDL_v1 egg must contain "image" or a non-empty "images" array.');
        }
    }

    if (!array_key_exists('startup', $egg) || !is_string($egg['startup']) || trim($egg['startup']) === '') {
        throw new HelperFailure($prefix . 'egg must contain a non-empty "startup" command string.');
    }

    $config = $egg['config'] ?? null;
    if (!is_array($config)) {
        throw new HelperFailure($prefix . 'egg must contain a "config" object.');
    }
    foreach (['files', 'startup', 'logs'] as $key) {
        if (!array_key_exists($key, $config) || !is_string($config[$key])) {
            throw new HelperFailure($prefix . "egg config.{$key} must be a JSON-encoded string (as exported by Pterodactyl).");
        }
        json_decode($config[$key]);
        if (json_last_error() !== JSON_ERROR_NONE) {
            throw new HelperFailure($prefix . "egg config.{$key} is not valid JSON: " . json_last_error_msg());
        }
    }
    if (!array_key_exists('stop', $config) || !is_string($config['stop']) || trim($config['stop']) === '') {
        throw new HelperFailure($prefix . 'egg config.stop must be a non-empty string.');
    }
    if (helper_strlen($config['stop']) > 191) {
        throw new HelperFailure($prefix . 'egg config.stop is longer than 191 characters.');
    }

    $variables = $egg['variables'] ?? [];
    if (!is_array($variables)) {
        throw new HelperFailure($prefix . '"variables" must be an array.');
    }
    foreach ($variables as $idx => $variable) {
        if (!is_array($variable)) {
            throw new HelperFailure($prefix . "variable #{$idx} is not an object.");
        }
        foreach (['name', 'env_variable'] as $field) {
            if (!isset($variable[$field]) || !is_string($variable[$field]) || trim($variable[$field]) === '') {
                throw new HelperFailure($prefix . "variable #{$idx} is missing '{$field}'.");
            }
        }
    }
    return ['name' => $name, 'version' => $version];
}

/**
 * Read and normalize an egg source file into a list of egg arrays.
 *
 * @return list<array>
 */
function load_egg_file(string $file): array
{
    if (!is_file($file) || !is_readable($file)) {
        throw new HelperFailure("Egg file is not readable: {$file}");
    }
    $raw = file_get_contents($file);
    if ($raw === false || trim($raw) === '') {
        throw new HelperFailure("Egg file is empty: {$file}");
    }
    $data = json_decode($raw, true, 512, JSON_THROW_ON_ERROR);
    if (!is_array($data)) {
        throw new HelperFailure('Egg file must contain a JSON object or array of objects.');
    }
    if ($data === []) {
        throw new HelperFailure('Egg file contains no egg definitions.');
    }
    $eggs = array_is_list($data) ? $data : [$data];
    foreach ($eggs as $idx => $egg) {
        if (!is_array($egg)) {
            throw new HelperFailure('Egg definition #' . ($idx + 1) . ' is not a JSON object.');
        }
    }
    return $eggs;
}

function temp_egg_file(array $egg): string
{
    global $TEMP_FILES;
    $tmp = tempnam(sys_get_temp_dir(), 'drahost-egg-');
    if ($tmp === false) {
        throw new RuntimeException('Unable to create temporary egg file.');
    }
    chmod($tmp, 0600);
    $json = json_encode($egg, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_PRETTY_PRINT);
    if ($json === false || file_put_contents($tmp, $json) === false) {
        @unlink($tmp);
        throw new RuntimeException('Unable to write temporary egg file.');
    }
    $TEMP_FILES[] = $tmp;
    return $tmp;
}

function make_uploaded_file(string $path): \Illuminate\Http\UploadedFile
{
    return new \Illuminate\Http\UploadedFile($path, basename($path), 'application/json', UPLOAD_ERR_OK, true);
}

function cleanup_temp_files(): void
{
    global $TEMP_FILES;
    foreach ($TEMP_FILES as $file) {
        if (is_file($file)) {
            @unlink($file);
        }
    }
    $TEMP_FILES = [];
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

function cmd_ensure_admin(): void
{
    $email = trim(req_opt('email'));
    $username = trim(req_opt('username'));
    $firstName = trim(opt('first-name', 'DraHost') ?? 'DraHost');
    $lastName = trim(opt('last-name', 'Admin') ?? 'Admin');
    $passwordFile = req_opt('password-file');
    $rootAdmin = flag('admin') || opt('admin', '1') === '1';

    if (filter_var($email, FILTER_VALIDATE_EMAIL) === false) {
        throw new HelperFailure("Invalid admin email: {$email}");
    }
    if (!is_file($passwordFile) || !is_readable($passwordFile)) {
        throw new HelperFailure("Admin password file is not readable: {$passwordFile}");
    }

    bootstrap_panel();
    /** @var \Pterodactyl\Models\User $userModel */
    $userModel = \Pterodactyl\Models\User::query();
    $matches = (clone $userModel)->where('email', $email)->orWhere('username', $username)->get();
    if ($matches->count() > 1) {
        throw new HelperFailure('Conflicting users exist: email and username belong to different accounts.');
    }
    if ($matches->count() === 1) {
        $user = $matches->first();
        if ($user->email !== $email || $user->username !== $username) {
            throw new HelperFailure('A user already exists with the same email or username but different details; refusing to modify it.');
        }
        if (!$user->root_admin) {
            throw new HelperFailure("User '{$username}' already exists but is not a root administrator.");
        }
        emit_json([
            'ok' => true,
            'created' => false,
            'id' => $user->id,
            'uuid' => $user->uuid,
            'email' => $user->email,
            'username' => $user->username,
        ]);
        return;
    }

    $password = file_get_contents($passwordFile);
    if ($password === false) {
        throw new HelperFailure('Unable to read admin password file.');
    }
    $password = rtrim($password, "\r\n");
    if (strlen($password) < 8) {
        throw new HelperFailure('Admin password must be at least 8 characters long.');
    }

    /** @var \Pterodactyl\Services\Users\UserCreationService $service */
    $service = app_instance()->make(\Pterodactyl\Services\Users\UserCreationService::class);
    $user = $service->handle([
        'email' => $email,
        'username' => $username,
        'name_first' => $firstName,
        'name_last' => $lastName,
        'password' => $password,
        'root_admin' => $rootAdmin,
    ]);
    emit_json([
        'ok' => true,
        'created' => true,
        'id' => $user->id,
        'uuid' => $user->uuid,
        'email' => $user->email,
        'username' => $user->username,
    ]);
}

function cmd_ensure_api_key(): void
{
    $userId = (int) req_opt('user-id');
    $memo = opt('memo', 'DraHost Installer') ?? 'DraHost Installer';
    bootstrap_panel();
    $app = app_instance();

    $user = \Pterodactyl\Models\User::query()->find($userId);
    if ($user === null) {
        throw new HelperFailure("Panel user #{$userId} does not exist.");
    }
    if (!$user->root_admin) {
        throw new HelperFailure("Panel user #{$userId} is not a root administrator; Application API keys need root admin.");
    }

    $existing = \Pterodactyl\Models\ApiKey::query()
        ->where('user_id', $userId)
        ->where('key_type', \Pterodactyl\Models\ApiKey::TYPE_APPLICATION)
        ->where('memo', $memo)
        ->first();
    if ($existing !== null) {
        $plainToken = decrypt($existing->token);
        emit_json([
            'ok' => true,
            'created' => false,
            'id' => $existing->id,
            'identifier' => $existing->identifier,
            'key' => $existing->identifier . $plainToken,
            'memo' => $existing->memo,
        ]);
        return;
    }

    // Least privilege (AdminAcl bitmask: READ=1, WRITE=2, both=3).
    // Read/write nodes, allocations and locations; read nests and eggs only.
    $permissions = [
        'r_servers' => 0,
        'r_nodes' => 3,
        'r_allocations' => 3,
        'r_users' => 0,
        'r_locations' => 3,
        'r_nests' => 1,
        'r_eggs' => 1,
        'r_database_hosts' => 0,
        'r_server_databases' => 0,
    ];
    /** @var \Pterodactyl\Services\Api\KeyCreationService $service */
    $service = $app->make(\Pterodactyl\Services\Api\KeyCreationService::class);
    $key = $service->setKeyType(\Pterodactyl\Models\ApiKey::TYPE_APPLICATION)
        ->handle(['memo' => $memo, 'user_id' => $userId], $permissions);
    $plainToken = decrypt($key->token);
    emit_json([
        'ok' => true,
        'created' => true,
        'id' => $key->id,
        'identifier' => $key->identifier,
        'key' => $key->identifier . $plainToken,
        'memo' => $key->memo,
    ]);
}

function cmd_import_egg(): void
{
    $file = req_opt('file');
    $nestName = trim(req_opt('nest'));
    $author = trim(opt('author', '') ?? '');
    $nestDescription = opt('nest-description', 'Eggs managed by DraHost Installer') ?? 'Eggs managed by DraHost Installer';
    if ($author === '' || filter_var($author, FILTER_VALIDATE_EMAIL) === false) {
        throw new HelperFailure('A valid --author email is required to create a nest.');
    }

    $eggs = load_egg_file($file);
    $validated = [];
    $seen = [];
    foreach ($eggs as $idx => $egg) {
        $info = validate_egg($egg, 'egg #' . ($idx + 1));
        $key = helper_lower($info['name']);
        if (isset($seen[$key])) {
            throw new HelperFailure("Duplicate egg name '{$info['name']}' inside the source file.");
        }
        $seen[$key] = true;
        $validated[] = ['egg' => $egg, 'name' => $info['name']];
    }

    bootstrap_panel();
    $app = app_instance();
    /** @var \Pterodactyl\Services\Nests\NestCreationService $nestService */
    $nestService = $app->make(\Pterodactyl\Services\Nests\NestCreationService::class);
    /** @var \Pterodactyl\Services\Eggs\Sharing\EggImporterService $importer */
    $importer = $app->make(\Pterodactyl\Services\Eggs\Sharing\EggImporterService::class);

    $nest = \Pterodactyl\Models\Nest::query()->where('name', $nestName)->first();
    $nestCreated = false;
    if ($nest === null) {
        $nest = $nestService->handle(['name' => $nestName, 'description' => $nestDescription], $author);
        $nestCreated = true;
    }

    $existing = [];
    foreach (\Pterodactyl\Models\Egg::query()->where('nest_id', $nest->id)->get() as $row) {
        $existing[helper_lower(trim((string) $row->name))] = $row->id;
    }

    $results = [];
    $failed = 0;
    foreach ($validated as $item) {
        $key = helper_lower($item['name']);
        if (isset($existing[$key])) {
            $results[] = [
                'name' => $item['name'],
                'status' => 'exists',
                'egg_id' => $existing[$key],
                'message' => 'An egg with this name already exists in the nest; left unchanged.',
            ];
            continue;
        }
        $tmp = null;
        try {
            $tmp = temp_egg_file($item['egg']);
            $egg = $importer->handle(make_uploaded_file($tmp), (int) $nest->id);
            $existing[$key] = $egg->id;
            $results[] = [
                'name' => $egg->name,
                'status' => 'imported',
                'egg_id' => $egg->id,
                'variables' => $egg->variables()->count(),
            ];
        } catch (Throwable $e) {
            $failed++;
            $results[] = [
                'name' => $item['name'],
                'status' => 'failed',
                'message' => normalize_exception($e),
            ];
        } finally {
            if (is_string($tmp) && is_file($tmp)) {
                @unlink($tmp);
            }
        }
    }

    emit_json([
        'ok' => $failed === 0,
        'nest' => [
            'id' => $nest->id,
            'name' => $nest->name,
            'created' => $nestCreated,
        ],
        'eggs' => $results,
        'failed' => $failed,
    ]);
    if ($failed > 0) {
        // The detailed per-egg summary has already been written to the output
        // target; exit non-zero without overwriting it with a generic error.
        cleanup_temp_files();
        fwrite(STDERR, "panel-helper: {$failed} egg(s) failed to import; see the JSON result for details.\n");
        exit(3);
    }
}

function cmd_update_egg(): void
{
    $eggId = (int) req_opt('egg-id');
    $file = req_opt('file');
    $eggs = load_egg_file($file);
    if (count($eggs) !== 1) {
        throw new HelperFailure('update-egg expects a file containing exactly one egg definition.');
    }
    validate_egg($eggs[0], 'egg #1');

    bootstrap_panel();
    $app = app_instance();
    $egg = \Pterodactyl\Models\Egg::query()->find($eggId);
    if ($egg === null) {
        throw new HelperFailure("Egg #{$eggId} does not exist.");
    }
    /** @var \Pterodactyl\Services\Eggs\Sharing\EggUpdateImporterService $updater */
    $updater = $app->make(\Pterodactyl\Services\Eggs\Sharing\EggUpdateImporterService::class);
    $tmp = temp_egg_file($eggs[0]);
    try {
        $updated = $updater->handle($egg, make_uploaded_file($tmp));
    } finally {
        if (is_file($tmp)) {
            @unlink($tmp);
        }
    }
    emit_json([
        'ok' => true,
        'egg_id' => $updated->id,
        'name' => $updated->name,
        'variables' => $updated->variables()->count(),
    ]);
}

function export_egg_to_file(int $eggId, string $output): array
{
    /** @var \Pterodactyl\Services\Eggs\Sharing\EggExporterService $exporter */
    $exporter = app_instance()->make(\Pterodactyl\Services\Eggs\Sharing\EggExporterService::class);
    $json = $exporter->handle($eggId);
    if (!is_string($json) || json_decode($json) === null) {
        throw new RuntimeException("Egg exporter returned invalid JSON for egg #{$eggId}.");
    }
    atomic_write($output, $json . "\n", 0600);
    $egg = \Pterodactyl\Models\Egg::query()->find($eggId);
    return [
        'egg_id' => $eggId,
        'name' => $egg?->name,
        'file' => $output,
        'sha256' => hash('sha256', $json . "\n"),
    ];
}

function cmd_export_egg(): void
{
    $eggId = (int) req_opt('egg-id');
    // --file is the exported egg JSON; --output (if any) receives this command's
    // JSON result, so the two never overwrite each other.
    $file = req_opt('file');
    bootstrap_panel();
    $result = export_egg_to_file($eggId, $file);
    emit_json(['ok' => true] + $result);
}

function cmd_export_eggs(): void
{
    $nestName = req_opt('nest-name');
    $dir = rtrim(req_opt('dir'), '/');
    bootstrap_panel();
    $nest = \Pterodactyl\Models\Nest::query()->where('name', $nestName)->first();
    if ($nest === null) {
        emit_json(['ok' => true, 'nest' => null, 'eggs' => []]);
        return;
    }
    if (!is_dir($dir) && !mkdir($dir, 0700, true) && !is_dir($dir)) {
        throw new RuntimeException("Cannot create export directory: {$dir}");
    }
    chmod($dir, 0700);
    $files = [];
    $eggs = \Pterodactyl\Models\Egg::query()->where('nest_id', $nest->id)->orderBy('id')->get();
    foreach ($eggs as $egg) {
        $slug = trim((string) preg_replace('/[^a-z0-9]+/', '-', helper_lower((string) $egg->name)), '-');
        if ($slug === '') {
            $slug = 'egg';
        }
        $path = $dir . '/egg-' . $egg->id . '-' . substr($slug, 0, 60) . '.json';
        $files[] = export_egg_to_file((int) $egg->id, $path);
    }
    emit_json([
        'ok' => true,
        'nest' => ['id' => $nest->id, 'name' => $nest->name],
        'eggs' => $files,
    ]);
}

function cmd_node_yaml(): void
{
    $nodeId = (int) req_opt('node-id');
    // --yaml-output is the Wings config.yml; --output receives this JSON result.
    $output = req_opt('yaml-output');
    bootstrap_panel();
    $node = \Pterodactyl\Models\Node::query()->find($nodeId);
    if ($node === null) {
        throw new HelperFailure("Node #{$nodeId} does not exist.");
    }
    $yaml = $node->getYamlConfiguration();
    if (!is_string($yaml) || trim($yaml) === '') {
        throw new HelperFailure('Panel returned an empty Wings configuration.');
    }
    $config = $node->getConfiguration();
    $ssl = (bool) ($config['api']['ssl']['enabled'] ?? false);
    $behindProxy = (bool) $node->behind_proxy;
    // Refuse to hand Wings a configuration that would expose an unencrypted or
    // proxy-mismatched API when a certificate is expected.
    if ($node->scheme === 'https' && !$ssl) {
        throw new HelperFailure('Node scheme is https but the generated Wings configuration does not enable api.ssl. Issue the certificate for the node FQDN before generating the configuration.');
    }
    if ($behindProxy && !$ssl) {
        throw new HelperFailure('Node has behind_proxy=true but SSL is disabled; refusing to generate an inconsistent Wings configuration.');
    }
    atomic_write($output, $yaml, 0600);
    emit_json([
        'ok' => true,
        'node_id' => $node->id,
        'uuid' => $node->uuid,
        'fqdn' => $node->fqdn,
        'scheme' => $node->scheme,
        'behind_proxy' => $behindProxy,
        'daemon_listen' => $node->daemonListen,
        'daemon_sftp' => $node->daemonSFTP,
        'ssl_enabled' => $ssl,
        'config_path' => $output,
        'bytes' => strlen($yaml),
        'sha256' => hash('sha256', $yaml),
    ]);
}

function cmd_verify_wings(): void
{
    $nodeId = (int) req_opt('node-id');
    bootstrap_panel();
    $node = \Pterodactyl\Models\Node::query()->find($nodeId);
    if ($node === null) {
        throw new HelperFailure("Node #{$nodeId} does not exist.");
    }
    try {
        /** @var \Pterodactyl\Repositories\Wings\DaemonConfigurationRepository $repo */
        $repo = app_instance()->make(\Pterodactyl\Repositories\Wings\DaemonConfigurationRepository::class);
        $info = $repo->setNode($node)->getSystemInformation();
    } catch (Throwable $e) {
        $prev = $e->getPrevious();
        $detail = $prev ? normalize_exception($prev) : normalize_exception($e);
        throw new HelperFailure('Panel could not reach Wings: ' . $detail);
    }
    if (!is_array($info) || empty($info['version'])) {
        throw new HelperFailure('Wings responded but the system information payload was unexpected.');
    }
    emit_json([
        'ok' => true,
        'node_id' => $node->id,
        'fqdn' => $node->fqdn,
        'wings_version' => (string) $info['version'],
        'architecture' => (string) ($info['architecture'] ?? ''),
        'os' => (string) ($info['os'] ?? ''),
        'kernel_version' => (string) ($info['kernel_version'] ?? ''),
        'cpu_count' => (int) ($info['cpu_count'] ?? 0),
    ]);
}

function cmd_panel_status(): void
{
    bootstrap_panel();
    $app = app_instance();
    try {
        \Illuminate\Support\Facades\DB::connection()->getPdo();
    } catch (Throwable $e) {
        throw new HelperFailure('Panel cannot connect to its database: ' . normalize_exception($e));
    }
    $result = [
        'ok' => true,
        'php_version' => PHP_VERSION,
        'laravel_version' => $app->version(),
        'database' => true,
        'users' => \Pterodactyl\Models\User::query()->count(),
        'nests' => \Pterodactyl\Models\Nest::query()->count(),
        'eggs' => \Pterodactyl\Models\Egg::query()->count(),
        'nodes' => \Pterodactyl\Models\Node::query()->count(),
        'servers' => \Pterodactyl\Models\Server::query()->count(),
    ];
    $email = opt('email');
    if (is_string($email) && $email !== '') {
        $admin = \Pterodactyl\Models\User::query()->where('email', $email)->first();
        $result['admin_found'] = $admin !== null && (bool) $admin->root_admin;
    }
    $nestName = opt('nest-name');
    if (is_string($nestName) && $nestName !== '') {
        $nest = \Pterodactyl\Models\Nest::query()->where('name', $nestName)->first();
        $result['nest'] = $nest === null ? null : ['id' => $nest->id, 'name' => $nest->name, 'eggs' => $nest->eggs()->count()];
    }
    emit_json($result);
}

function cmd_validate_egg(): void
{
    // Pure validation: does not bootstrap the Panel and works before install.
    $file = req_opt('file');
    $eggs = load_egg_file($file);
    $summary = [];
    $seen = [];
    foreach ($eggs as $idx => $egg) {
        $info = validate_egg($egg, 'egg #' . ($idx + 1));
        $key = helper_lower($info['name']);
        if (isset($seen[$key])) {
            throw new HelperFailure("Duplicate egg name '{$info['name']}' inside the source file.");
        }
        $seen[$key] = true;
        $summary[] = [
            'name' => $info['name'],
            'version' => $info['version'],
            'variables' => count($egg['variables'] ?? []),
        ];
    }
    emit_json(['ok' => true, 'count' => count($summary), 'eggs' => $summary]);
}

function cmd_clear_cache(): void
{
    bootstrap_panel();
    $app = app_instance();
    $kernel = $app->make(\Illuminate\Contracts\Console\Kernel::class);
    $kernel->call('config:clear');
    $kernel->call('cache:clear');
    $kernel->call('view:clear');
    $kernel->call('route:clear');
    emit_json(['ok' => true, 'output' => trim($kernel->output())]);
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

try {
    if ($argc < 2) {
        throw new HelperFailure('Usage: panel-helper.php <command> [--option=value ...]');
    }
    $COMMAND = (string) $argv[1];
    foreach (array_slice($argv, 2) as $arg) {
        if (str_starts_with($arg, '--')) {
            $arg = substr($arg, 2);
            $eq = strpos($arg, '=');
            if ($eq === false) {
                $OPTIONS[$arg] = true;
            } else {
                $OPTIONS[substr($arg, 0, $eq)] = substr($arg, $eq + 1);
            }
        } else {
            $POSITIONAL[] = $arg;
        }
    }
    $OUTPUT_PATH = opt('output');

    switch ($COMMAND) {
        case 'ensure-admin':
            cmd_ensure_admin();
            break;
        case 'ensure-api-key':
            cmd_ensure_api_key();
            break;
        case 'import-egg':
            cmd_import_egg();
            break;
        case 'update-egg':
            cmd_update_egg();
            break;
        case 'export-egg':
            cmd_export_egg();
            break;
        case 'export-eggs':
            cmd_export_eggs();
            break;
        case 'node-yaml':
            cmd_node_yaml();
            break;
        case 'verify-wings':
            cmd_verify_wings();
            break;
        case 'panel-status':
            cmd_panel_status();
            break;
        case 'validate-egg':
            cmd_validate_egg();
            break;
        case 'clear-cache':
            cmd_clear_cache();
            break;
        default:
            throw new HelperFailure("Unknown command '{$COMMAND}'.");
    }
    cleanup_temp_files();
    exit(0);
} catch (HelperFailure $e) {
    cleanup_temp_files();
    try {
        emit_json(['ok' => false, 'error' => $e->getMessage()]);
    } catch (Throwable $ignored) {
        fwrite(STDERR, '{"ok":false,"error":"Unable to write failure result"}' . "\n");
    }
    fwrite(STDERR, 'panel-helper: ' . $e->getMessage() . "\n");
    exit($e->exitCode);
} catch (Throwable $e) {
    $message = normalize_exception($e);
    cleanup_temp_files();
    try {
        emit_json(['ok' => false, 'error' => $message]);
    } catch (Throwable $ignored) {
        fwrite(STDERR, '{"ok":false,"error":"Unable to write failure result"}' . "\n");
    }
    fwrite(STDERR, 'panel-helper: ' . $message . "\n");
    exit(1);
}
