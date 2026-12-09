local argokit = import 'github.com/kartverket/argokit/v2/jsonnet/argokit.libsonnet';
local application = argokit.appAndObjects.application;

// Image name and version are concatenated. The action cannot rewrite this
// pattern: put the full reference (name:tag) in one string literal instead.
local version = 'v1.0.0';

application.new('split-tag', 'ghcr.io/kartverket/my-app:' + version, 8080)
