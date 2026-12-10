{
  apiVersion: 'skiperator.kartverket.no/v1alpha1',
  kind: 'Application',
  metadata: { name: 'my-app' },
  spec: {
    image: 'ghcr.io/kartverket/my-app:v1.0.0',
    port: 8080,
  },
}
