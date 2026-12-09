local argokit = import 'github.com/kartverket/argokit/v2/jsonnet/argokit.libsonnet';
local application = argokit.appAndObjects.application;

// A look-alike image that must NOT be touched.
local worker = 'ghcr.io/kartverket/my-app-worker:v9';

// Positional arguments: application.new(name, image, port)
application.new(
  'my-app',
  'ghcr.io/kartverket/my-app:old-tag@sha256:0000000000000000000000000000000000000000000000000000000000000000',
  8080
)
// keep this comment, formatting must be preserved
+ application.withReplicas(initial=2, max=5, targetCpuUtilization=80)
+ application.forHostnames('my-app.dev.example.no')
