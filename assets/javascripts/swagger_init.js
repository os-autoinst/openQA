window.onload = function () {
  const swaggerUi = document.getElementById('swagger-ui');
  const definitionURL = (swaggerUi && swaggerUi.dataset.specUrl) || '/openapi-generated.yaml';
  window.ui = SwaggerUIBundle({
    url: definitionURL,
    dom_id: '#swagger-ui',
    deepLinking: true,
    presets: [SwaggerUIBundle.presets.apis, SwaggerUIStandalonePreset],
    plugins: [SwaggerUIBundle.plugins.DownloadUrl],
    layout: 'StandaloneLayout',
    queryConfigEnabled: true,
    validatorUrl: 'https://validator.swagger.io/validator'
  });
};
