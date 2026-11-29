<?php
// railway-db.php ping|users|tables: what the entrypoint needs to know about the database,
// read with the same DB_* variables the app uses.
//   ping    exit 0 when the server accepts the login
//   users   prints the number of rows in `users`, or "missing" when the table isn't there
//   tables  prints the number of tables in the database
$dsn = sprintf('mysql:host=%s;port=%s;dbname=%s', getenv('DB_HOST'), getenv('DB_PORT') ?: '3306', getenv('DB_DATABASE'));
try {
    $pdo = new PDO($dsn, getenv('DB_USERNAME'), getenv('DB_PASSWORD'), [
        PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        PDO::ATTR_TIMEOUT => 5,
    ]);
} catch (Throwable $e) {
    fwrite(STDERR, $e->getMessage()."\n");
    exit(1);
}
switch ($argv[1] ?? 'ping') {
    case 'users':
        try {
            echo $pdo->query('SELECT COUNT(*) FROM users')->fetchColumn(), "\n";
        } catch (PDOException $e) {
            if ($e->getCode() !== '42S02') {
                fwrite(STDERR, $e->getMessage()."\n");
                exit(2);
            }
            echo "missing\n";
        }
        break;
    case 'tables':
        echo $pdo->query('SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()')->fetchColumn(), "\n";
        break;
}
