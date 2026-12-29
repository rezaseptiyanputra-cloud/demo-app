<?php
$pod   = gethostname();  // di Kubernetes nilainya = nama pod
$node  = getenv('NODE_NAME') ?: '-';
$ip    = getenv('POD_IP') ?: '-';
$versi = getenv('APP_VERSION');

if ($_SERVER['REQUEST_URI'] === '/text') {
    exit("pod=$pod node=$node ip=$ip version=$versi\n");
}
?>
<body style="background:<?= getenv('APP_COLOR') ?>;color:#fff;font-family:sans-serif;text-align:center;padding-top:30vh">
  <p>Dilayani oleh pod</p>
  <h1><?= $pod ?></h1>
  <p>Node: <?= $node ?> | IP pod: <?= $ip ?> | Versi: <?= $versi ?></p>
</body>
