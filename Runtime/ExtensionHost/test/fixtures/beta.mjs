export default {
  commands: {
    "com.example.beta.ping": async (input, ctx, api) => ({
      echo: input,
      pluginID: api.pluginID,
      beta: true,
    }),
  },
  async activate() {},
  async deactivate() {},
};
