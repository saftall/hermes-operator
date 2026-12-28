package conformance

import (
	"context"
	"fmt"
	"os"
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	hermesv1 "github.com/paperclipinc/hermes-operator/api/v1"
)

const operatorNamespace = "hermes-system"

// The operator gets no chance to clean up: its process receives SIGKILL on the
// kind node while it works through a batch of instances and requests.
var _ = Describe("failure injection", func() {
	const (
		changes = 3 // the first one creates the batch
		batch   = 20
	)

	It("finishes its work after a SIGKILL and leaves the running agent alone", func() {
		ctx := context.Background()
		c := newClient()
		ns := freshNamespace("failure")
		DeferCleanup(deleteNamespace, ns)

		manifest := func(name, suspended, value string) string {
			return fmt.Sprintf(`---
apiVersion: hermes.agent/v1
kind: HermesInstance
metadata: {name: %s, namespace: %s}
spec:
  suspended: %s
  image: {repository: ghcr.io/stubbi/hermes-agent, tag: v0.16.0}
  storage: {persistence: {enabled: true, size: 1Gi}}
  selfConfigure: {enabled: true, protectedKeys: [image], allowedActions: [envVars]}
  env: [{name: ROUND, value: %q}]
`, name, ns, suspended, value)
		}
		// Suspended instances get every object but no pod, so a large batch is cheap.
		names := make([]string, batch)
		for i := range names {
			names[i] = fmt.Sprintf("batch-%d", i)
		}
		// done counts the instances of the batch whose StatefulSet has the value.
		done := func(variable, value string) (n int) {
			var list appsv1.StatefulSetList
			if err := c.List(ctx, &list, client.InNamespace(ns)); err != nil {
				return -1
			}
			for _, sts := range list.Items {
				if strings.HasPrefix(sts.Name, "batch-") && envValues(sts.Spec.Template.Spec.Containers[0].Env, variable)[variable] == value {
					n++
				}
			}
			return n
		}

		interrupted := 0
		applyAndKill := func(what, yaml, variable, value string) {
			GinkgoHelper()
			By("killing the operator while it works on " + what)
			// The webhooks need a moment after the previous kill.
			Eventually(func() (string, error) { return kubectlApply(yaml) }).Should(ContainSubstring("batch-"))
			restarts := operatorRestarts(ctx, c)
			killOperator()
			n := done(variable, value)
			fmt.Fprintf(GinkgoWriter, "%s: %d of %d instances were done at the kill\n", what, n, batch)
			if n < batch {
				interrupted++
			}
			Eventually(func() int32 { return operatorRestarts(ctx, c) }).Should(BeNumerically(">", restarts))
			Eventually(func() int { return done(variable, value) }).Should(Equal(batch))
		}

		out, err := kubectlApply(manifest("running", "false", "0"))
		Expect(err).ToNot(HaveOccurred(), out)
		waitForInstanceReady(ctx, c, ns, "running", idempotencyReadyWait)
		agent := &corev1.Pod{}
		Expect(c.Get(ctx, types.NamespacedName{Namespace: ns, Name: "running-0"}, agent)).To(Succeed())
		before, err := captureFingerprint(ctx, c, ns, "running")
		Expect(err).ToNot(HaveOccurred())

		for i := range changes {
			var all strings.Builder
			for _, name := range names {
				all.WriteString(manifest(name, "true", fmt.Sprint(i)))
			}
			applyAndKill(fmt.Sprintf("change %d", i), all.String(), "ROUND", fmt.Sprint(i))
		}
		var requests strings.Builder
		for _, name := range names {
			fmt.Fprintf(&requests, `---
apiVersion: hermes.agent/v1
kind: HermesSelfConfig
metadata: {name: %[1]s, namespace: %[2]s}
spec: {instanceRef: %[1]s, addEnvVars: [{name: REQUESTED, value: "1"}]}
`, name, ns)
		}
		applyAndKill("self-config requests", requests.String(), "REQUESTED", "1")
		Expect(interrupted).To(BeNumerically(">", 0), "every kill came after the operator was done")

		By("checking what is left")
		for _, name := range names {
			_, err := captureFingerprint(ctx, c, ns, name)
			Expect(err).ToNot(HaveOccurred())
			sc := &hermesv1.HermesSelfConfig{}
			key := types.NamespacedName{Namespace: ns, Name: name}
			Eventually(func() hermesv1.SelfConfigPhase { _ = c.Get(ctx, key, sc); return sc.Status.Phase }).Should(Equal(hermesv1.SelfConfigPhaseApplied))
		}
		waitForInstanceReady(ctx, c, ns, "running", idempotencyReadyWait)
		after, err := captureFingerprint(ctx, c, ns, "running")
		Expect(err).ToNot(HaveOccurred())
		expectFingerprintUnchanged(before, after)
		same := &corev1.Pod{}
		Expect(c.Get(ctx, client.ObjectKeyFromObject(agent), same)).To(Succeed())
		Expect(same.UID).To(Equal(agent.UID), "the agent's pod was replaced")
		Expect(same.Status.ContainerStatuses[0].RestartCount).To(Equal(agent.Status.ContainerStatuses[0].RestartCount))
	})
})

// killOperator sends SIGKILL from the kind node. A forced pod deletion would not
// do: the kubelet still gives the process a short grace period.
func killOperator() {
	GinkgoHelper()
	node := os.Getenv("CONFORMANCE_KIND_NODE")
	if node == "" {
		node = "hermes-conformance-control-plane"
	}
	out, err := run("docker", "exec", node, "pkill", "-KILL", "-x", "manager")
	Expect(err).ToNot(HaveOccurred(), "kill the operator on node %s: %s", node, out)
}

func operatorRestarts(ctx context.Context, c client.Client) int32 {
	var pods corev1.PodList
	if err := c.List(ctx, &pods, client.InNamespace(operatorNamespace), client.MatchingLabels{"app.kubernetes.io/name": "hermes-operator"}); err != nil {
		return -1
	}
	var n int32
	for _, pod := range pods.Items {
		for _, s := range pod.Status.ContainerStatuses {
			n += s.RestartCount
		}
	}
	return n
}
