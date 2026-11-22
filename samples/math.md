# Math with $\LaTeX$

Inline math sits in the text: Euler's identity $e^{i\pi} + 1 = 0$, the quadratic roots
$x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}$ (a tall formula: its line grows to fit), and Greek
letters like $\alpha$, $\beta_i$ and $\Omega^2$. Ordinary lines keep their normal spacing.

A display formula on its own:

$$\int_0^1 x^2\,dx = \frac{1}{3}$$

A fenced `math` block:

```math
\sum_{k=1}^{n} k = \frac{n(n+1)}{2}
```

## Bigger constructs

$$\begin{pmatrix} a & b \\ c & d \end{pmatrix}^{-1} = \frac{1}{ad - bc}\begin{pmatrix} d & -b \\ -c & a \end{pmatrix}$$

$$f(x) = \begin{cases} x^2 & \text{if } x \ge 0 \\ -x & \text{otherwise} \end{cases}$$

$$\lim_{n \to \infty} \left(1 + \frac{1}{n}\right)^n = e \qquad \nabla \times \mathbf{E} = -\frac{\partial \mathbf{B}}{\partial t}$$

Colour works with `\textcolor`: $\textcolor{red}{x} + \textcolor{#00aa00}{y}$ (MicroTeX ignores `\color`
outside arrays, and wants `#RRGGBB`, not `#RGB`).

## In other places

- In a list item: $\sqrt[3]{(x-y)^3} = x - y$
- Display style inside a sentence: $$\sum_{i=1}^n i^2$$ stays in the line.

> A quote with $E = mc^2$ in it.

| Name | Formula |
|---|---|
| Area of a circle | $\pi r^2$ |
| Gaussian | $\frac{1}{\sigma\sqrt{2\pi}} e^{-\frac{(x-\mu)^2}{2\sigma^2}}$ |

## Errors

MicroTeX is lenient: a missing argument renders empty ($\frac{1}{$) and unknown commands show in red:

$$\begin{matrix} a & b \end{matrx}$$

It even recovers from $x^{2$ and $\left( \frac{a}{b}$. Errors it can't recover from show the
source in red instead of a formula: $a}b$ and

$$\frac{1}{2}}$$
