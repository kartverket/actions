local argokit = import 'github.com/kartverket/argokit/v2/jsonnet/argokit.libsonnet';
local application = argokit.appAndObjects.application;

// The image reference lives in a local, and arguments are named.
local image = 'ghcr.io/kartverket/my-app:v1.0.0';

application.new(
  name='my-app',
  image=image,
  port=8080,
)
+ application.withReplicas(initial=3, max=10, targetCpuUtilization=70)
+ application.forHostnames('my-app.example.no')
